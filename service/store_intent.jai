/*
Persisting an accepted update must not make slow I/O part of source admission.
An intent captures the evidence for that update while it is coherent, so a later writer need not consult mutable provider state to reconstruct it.

The capture owns copies of the source, context, and relevant document data.
Encoding turns those copies into artifacts and a proposed successor; the store lane and platform backend decide when that successor can be installed.
*/

#if TEST_HOOKS {
	test_capture_store_intent :: capture_store_intent;
	test_free_store_intent :: free_store_intent;
	test_encode_store_intent_source :: encode_store_intent_source;
	test_encode_store_intent_context :: encode_store_intent_context;
	test_encode_store_intent_document :: encode_store_intent_document;
	test_free_store_intent_artifacts :: free_store_intent_artifacts;
	test_store_intent_event_slots :: store_intent_event_slots;
	test_encode_store_intent_successor :: encode_store_intent_successor;
	test_free_store_intent_successor :: free_store_intent_successor;
}

#scope_module

// Captures source identity and bytes needed to persist a source slot from a publication intent.
Store_Intent_Source :: struct {
	revision:	[]u8;
	bytes:		[]u8;
}

// Captures the context identity that must accompany artifacts produced under that context.
Store_Intent_Context :: struct {
	identity:	[]u8;
	descriptor:	[]u8;
}

// Describes one artifact to persist without coupling the write to a live analysis result.
Store_Intent_Artifact :: struct {
	kind:	Store_Wire_Kind;
	text:	string;
	key:	Digest_128;
}

// Groups the slot changes for one document so they can be applied together.
Store_Intent_Document :: struct {
	identity:			[]u8;
	changes:			Store_Slot_Changes;
	path:				Path_Value;
	policy_version:		u32;
	disk_kind:			type_of(Disk_State.kind);
	disk_source:		Store_Intent_Source;
	disk_context:		Store_Intent_Context;
	disk_provenance:	Observation_Provenance;
	has_recovery:		bool;
	recovery_source:	Store_Intent_Source;
	recovery_context:	Store_Intent_Context;
	installation:		[]u8;
}

// Separates slots changed by an intent from slots inherited from the current store state.
Store_Slot_Changes :: enum_flags u8 {
	DISK;		// The intent changes the disk source slot.
	RECOVERY;	// The intent changes the recovery overlay slot.
}

// Owns the evidence captured for a durable update so asynchronous I/O never borrows a mutable model.
// Epoch and sequence identify the proposed progression; capturing it records intent, not proof that a successor was installed or that the live provider must roll back on a write failure.
Store_Intent :: struct {
	writer_epoch:	u64;
	sequence:		u64;
	session:		Session_ID;
	operation:		Operation_ID;
	frontier:		[]u8;
	documents:		[]Store_Intent_Document;
	backing:		[]u8;
	allocator:		Allocator;
}

// Groups artifact changes associated with an intent for publication or coalescing.
Store_Intent_Artifacts :: struct {
	items:		[6]Store_Intent_Artifact;
	count:		s64;
	allocator:	Allocator;
}

// Identifies a document within an intent without duplicating its publication payload.
Store_Intent_Document_Ref :: struct {
	key:	Digest_128;
	length:	u64;
}

// Carries successor state used to decide what an intent preserves or supersedes.
Store_Intent_Successor :: struct {
	head:		string;
	manifest:	string;
	allocator:	Allocator;
}

// Keeps copied intent data alive when the store lane outlives the submitting operation.
Store_Intent_Copy :: struct {
	bytes:	[]u8;
	used:	u64;
	limit:	u64;
	failed:	bool;
}

encode_store_intent_source :: (
	source: Store_Intent_Source,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> (ok: bool, artifact: Store_Intent_Artifact) {
	values := Store_Wire_Value.[
		{type = .RECORD},
		{type = .KEY, bytes = source.revision},
		{type = .BYTES, bytes = source.bytes},
	];
	ok, text, key := encode_store_record(.SOURCE, values, limits, allocator);
	return ok, ifx ok
		then Store_Intent_Artifact.{.SOURCE, text, key}
		else .{};
}

encode_store_intent_context :: (
	admitted: Store_Intent_Context,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> (ok: bool, artifact: Store_Intent_Artifact) {
	values := Store_Wire_Value.[
		{type = .RECORD},
		{type = .KEY, bytes = admitted.identity},
		{type = .KEY, bytes = admitted.descriptor},
	];
	ok, text, key := encode_store_record(.CONTEXT, values, limits, allocator);
	return ok, ifx ok
		then Store_Intent_Artifact.{.CONTEXT, text, key}
		else .{};
}

store_intent_event_slots :: (before: *Document_State, event: *Document_Event) -> Store_Slot_Changes {
	if event.kind == {
		case .SET_OVERLAY;	#through;
		case .EDIT_OVERLAY;	#through;
		case .RESTORE_OVERLAY;
			return .RECOVERY;

		case .OBSERVE_DISK;
			return .DISK;

		case .ACK_SAVE;
			saved := event.ack_save;
			if (
				before && before.has_overlay && before.overlay.source
				&& bytes_equal(before.overlay.installation_revision, saved.expected_overlay_revision)
				&& bytes_equal(before.overlay.source.revision, saved.written_source_revision)
			) {
				return .DISK | .RECOVERY;
			}


			return .DISK;

		case .RESET_OVERLAY;
			return .DISK | .RECOVERY;
	}


	return 0;
}

free_store_intent_successor :: (proposal: *Store_Intent_Successor) {
	free(proposal.head.data,, proposal.allocator);
	free(proposal.manifest.data,, proposal.allocator);
	proposal.* = {};
}

encode_store_intent_successor :: (
	intent: *Store_Intent,
	previous: []Store_Wire_Value,
	generation: u64,
	commit_nonce: u64,
	documents: []Store_Intent_Document_Ref,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> (ok: bool, proposal: Store_Intent_Successor) {
	if !intent.sequence || !intent.frontier.count {
		return false, {};
	}


	ok, proposal := encode_store_successor(
		intent.writer_epoch,
		intent.sequence,
		{
			type = .KEY,
			bytes = intent.frontier
		},
		previous,
		generation,
		commit_nonce,
		documents,
		false,
		binding,
		limits,
		allocator
	);

	return ok, proposal;
}

encode_store_successor :: (
	writer_epoch: u64,
	sequence: u64,
	frontier: Store_Wire_Value,
	previous: []Store_Wire_Value,
	generation: u64,
	commit_nonce: u64,
	documents: []Store_Intent_Document_Ref,
	clear_history: bool,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (ok: bool, proposal: Store_Intent_Successor) {
	if (
		previous.count < 14 || previous[12].number > ((previous.count - 14) / 5).(u64)
		|| !generation || generation == U64_MAX || !commit_nonce || !writer_epoch
		|| documents.count.(u64) > limits.elements || documents.count > (S64_MAX - previous.count) / 5
	) {
		return false, {};
	}


	available := limits;
	value_limit := min(available.transaction_bytes / size_of(Store_Wire_Value), S64_MAX.(u64));
	history_start := 13 + 5 * previous[12].number.(s64);
	history := ([]Store_Wire_Value).{previous.count - history_start, previous.data + history_start};
	empty_history := Store_Wire_Value.{type = .ARRAY};
	if clear_history {
		history = {1, *empty_history};
	}
	value_count := 13 + 5 * documents.count + history.count;
	if value_count.(u64) > value_limit {
		return false, {};
	}


	available.transaction_bytes -= value_count.(u64) * size_of(Store_Wire_Value);
	epoch := epoch_bytes_le(writer_epoch);
	nonce := epoch_bytes_le(commit_nonce);
	commit_ok, commit := try_output_key(allocator, "store-commit", binding.store_namespace, epoch, nonce);
	if !commit_ok {
		return false, {};
	}


	defer free(commit.data,, allocator);

	if commit.count.(u64) > available.transaction_bytes {
		return false, {};
	}


	available.transaction_bytes -= commit.count.(u64);
	values_ok, storage := try_output_array(allocator, value_count, Store_Wire_Value);
	if !values_ok {
		return false, {};
	}


	defer free(storage.data,, allocator);

	values: []Store_Wire_Value = {0, storage.data};
	append_store_intent_values(*values, .{type = .RECORD});
	append_store_intent_values(*values, .{type = .BYTES, bytes = binding.store_namespace});
	append_store_intent_fields(*values, {5, previous.data + 2});
	append_store_intent_values(*values, .{type = .KEY, bytes = commit});
	append_store_intent_values(*values, .{type = .KEY, bytes = previous[7].bytes});
	append_store_intent_values(*values, .{type = .UNSIGNED, number = writer_epoch});
	append_store_intent_values(*values, .{type = .UNSIGNED, number = sequence});
	append_store_intent_values(*values, frontier);
	append_store_intent_values(*values, .{type = .ARRAY, number = documents.count.(u64)});
	for * documents {
		append_store_intent_ref_values(*values, .DOCUMENT, *it.key, it.length);
	}

	append_store_intent_fields(*values, history);
	manifest_ok, manifest, manifest_key := encode_store_record(.MANIFEST, values, available, allocator, binding);
	if !manifest_ok {
		return false, {};
	}


	proposal := Store_Intent_Successor.{manifest = manifest, allocator = allocator};
	if manifest.count.(u64) > available.transaction_bytes {
		free_store_intent_successor(*proposal);
		return false, {};
	}


	available.transaction_bytes -= manifest.count.(u64);
	head_values := store_head_values(binding, commit, generation + 1, *manifest_key, manifest.count.(u64));
	head_ok, head, _ := encode_store_record(.HEAD, head_values, available, allocator, binding);
	if !head_ok {
		free_store_intent_successor(*proposal);
		return false, {};
	}


	proposal.head = head;
	return true, proposal;
}

free_store_intent_artifacts :: (artifacts: *Store_Intent_Artifacts) {
	for 0..artifacts.count - 1 {
		free(artifacts.items[it].text.data,, artifacts.allocator);
	}

	artifacts.* = {};
}

encode_store_intent_document :: (
	intent: *Store_Intent,
	document: *Store_Intent_Document,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	preserved_disk: []Store_Wire_Value = [],
	preserved_recovery: []Store_Wire_Value = [],
	allocator: Allocator = context.allocator
) -> (ok: bool, artifacts: Store_Intent_Artifacts) {
	available := limits;
	artifacts := Store_Intent_Artifacts.{allocator = allocator};
	complete := false;
	defer {
		if !complete {
			free_store_intent_artifacts(*artifacts);
		}
	}

	encoding := ifx document.path.encoding == .POSIX_BYTES then POSIX_BYTES else WINDOWS_UTF16LE;
	path_ok, path := try_output_key(allocator, "path", xx encoding, document.path.code_units);
	if !path_ok {
		return false, {};
	}


	defer free(path.data,, allocator);

	if path.count.(u64) > available.transaction_bytes {
		return false, {};
	}


	available.transaction_bytes -= path.count.(u64);
	stamp := Store_Wire_Value.[
		{type = .RECORD},
		{type = .UNSIGNED, number = intent.writer_epoch},
		{type = .UNSIGNED, number = intent.sequence},
		{type = .VARIANT},
		{type = .KEY, bytes = xx intent.session},
		{type = .KEY, bytes = xx intent.operation},
	];
	values: [64]Store_Wire_Value;
	fields: []Store_Wire_Value = {0, values.data};
	append_store_intent_values(*fields, .{type = .RECORD});
	append_store_intent_values(*fields, .{type = .KEY, bytes = document.identity});
	append_store_intent_values(*fields, .{type = .RECORD});
	append_store_intent_values(*fields, .{type = .KEY, bytes = document.identity});
	append_store_intent_values(*fields, .{type = .KEY, bytes = path});
	append_store_intent_values(*fields, .{type = .UNSIGNED, number = document.policy_version});
	if preserved_disk.count {
		if preserved_disk.count > 24 {
			return false, {};
		}


		append_store_intent_fields(*fields, preserved_disk);
	} else {
		append_store_intent_values(*fields, .{type = .RECORD});
		append_store_intent_fields(*fields, stamp);
		disk_state: u64;
		if document.disk_kind == .PRESENT {
			disk_state = 2;
		} else if document.disk_kind == .ABSENT {
			disk_state = 1;
		} else if document.disk_kind != .UNKNOWN {
			return false, {};
		}

		append_store_intent_values(*fields, .{type = .VARIANT, number = disk_state});
		if disk_state && !encode_store_intent_disk(*fields, document, disk_state == 2, *artifacts, *available) {
			return false, {};
		}
	}


	if preserved_recovery.count {
		if preserved_recovery.count > 12 {
			return false, {};
		}


		append_store_intent_fields(*fields, preserved_recovery);
	} else {
		append_store_intent_values(*fields, .{type = .VARIANT, number = document.has_recovery.(u64)});
		append_store_intent_fields(*fields, stamp);
		if document.has_recovery && !encode_store_intent_recovery(*fields, document, stamp, intent.frontier, binding, *artifacts, *available) {
			return false, {};
		}
	}


	encoded, text, key := encode_store_record(.DOCUMENT, fields, available, allocator, binding);
	if !keep_store_intent_artifact(*artifacts, *available, encoded, {.DOCUMENT, text, key}) {
		return false, {};
	}


	complete = true;
	return true, artifacts;
}

encode_store_intent_disk :: (
	fields: *[]Store_Wire_Value,
	document: *Store_Intent_Document,
	present: bool,
	artifacts: *Store_Intent_Artifacts,
	limits: *Store_Wire_Limits
) -> bool {
	if present {
		encoded, source := encode_store_intent_source(document.disk_source, limits.*, artifacts.allocator);
		if !keep_store_intent_artifact(artifacts, limits, encoded, source) {
			return false;
		}


		append_store_intent_reference(fields, *artifacts.items[artifacts.count - 1]);
	}

	encoded, admitted := encode_store_intent_context(document.disk_context, limits.*, artifacts.allocator);
	if !keep_store_intent_artifact(artifacts, limits, encoded, admitted) {
		return false;
	}


	append_store_intent_reference(fields, *artifacts.items[artifacts.count - 1]);
	provenance := document.disk_provenance;
	append_store_intent_values(fields, .{type = .RECORD});
	append_store_intent_values(fields, .{type = .BYTES, bytes = provenance.provider_identity});
	append_store_intent_values(fields, .{type = .BYTES, bytes = provenance.observation_token});
	append_store_intent_values(fields, .{type = .VARIANT, number = provenance.consistency.kind.(u64)});
	if provenance.consistency.kind == .COHERENT_CAPTURE {
		append_store_intent_values(fields, .{type = .BYTES, bytes = provenance.consistency.provider_namespace});
		append_store_intent_values(fields, .{type = .BYTES, bytes = provenance.consistency.capture_token});
	}

	return true;
}

encode_store_intent_recovery :: (
	fields: *[]Store_Wire_Value,
	document: *Store_Intent_Document,
	stamp: []Store_Wire_Value,
	frontier: []u8,
	binding: *Store_Record_Binding,
	artifacts: *Store_Intent_Artifacts,
	limits: *Store_Wire_Limits
) -> bool {
	encoded, source := encode_store_intent_source(document.recovery_source, limits.*, artifacts.allocator);
	if !keep_store_intent_artifact(artifacts, limits, encoded, source) {
		return false;
	}


	source_artifact := *artifacts.items[artifacts.count - 1];
	context_encoded, admitted := encode_store_intent_context(document.recovery_context, limits.*, artifacts.allocator);
	if !keep_store_intent_artifact(artifacts, limits, context_encoded, admitted) {
		return false;
	}


	values: [24]Store_Wire_Value;
	recovery: []Store_Wire_Value = {0, values.data};
	append_store_intent_values(*recovery, .{type = .RECORD});
	append_store_intent_values(*recovery, .{type = .KEY, bytes = binding.workspace});
	append_store_intent_values(*recovery, .{type = .KEY, bytes = document.identity});
	append_store_intent_reference(*recovery, source_artifact);
	append_store_intent_reference(*recovery, *artifacts.items[artifacts.count - 1]);
	append_store_intent_values(*recovery, .{type = .RECORD});
	append_store_intent_fields(*recovery, stamp);
	append_store_intent_values(*recovery, .{type = .KEY, bytes = document.installation});
	append_store_intent_values(*recovery, .{type = .KEY, bytes = frontier});
	append_store_intent_values(*recovery, .{type = .SIGNED, number = U64_MAX});
	valid, text, key := encode_store_record(.RECOVERY, recovery, limits.*, artifacts.allocator, binding);
	if !keep_store_intent_artifact(artifacts, limits, valid, {.RECOVERY, text, key}) {
		return false;
	}


	append_store_intent_reference(fields, *artifacts.items[artifacts.count - 1]);
	return true;
}

append_store_intent_values :: (target: *[]Store_Wire_Value, value: Store_Wire_Value) {
	(target.data + target.count).* = value;
	target.count += 1;
}

append_store_intent_fields :: (target: *[]Store_Wire_Value, values: []Store_Wire_Value) {
	memcpy(target.data + target.count, values.data, values.count * size_of(Store_Wire_Value));
	target.count += values.count;
}

append_store_intent_reference :: (target: *[]Store_Wire_Value, artifact: *Store_Intent_Artifact) {
	append_store_intent_ref_values(target, artifact.kind, *artifact.key, artifact.text.count.(u64));
}

append_store_intent_ref_values :: (target: *[]Store_Wire_Value, kind: Store_Wire_Kind, key: *Digest_128, length: u64) {
	_, schema := store_wire_names(kind);
	values := Store_Wire_Value.[
		{type = .RECORD},
		{type = .ENUM, number = kind.(u64)},
		{type = .BYTES, bytes = xx schema},
		{type = .KEY, bytes = key.bytes},
		{type = .UNSIGNED, number = length},
	];
	append_store_intent_fields(target, values);
}

keep_store_intent_artifact :: (
	artifacts: *Store_Intent_Artifacts,
	limits: *Store_Wire_Limits,
	encoded: bool,
	artifact: Store_Intent_Artifact
) -> bool {
	if !encoded {
		return false;
	}


	if artifact.text.count.(u64) > limits.transaction_bytes {
		free(artifact.text.data,, artifacts.allocator);
		return false;
	}


	limits.transaction_bytes -= artifact.text.count.(u64);
	artifacts.items[artifacts.count] = artifact;
	artifacts.count += 1;
	return true;
}

capture_store_intent :: (
	model: *Provider_Model,
	operation: Operation_ID,
	writer_epoch: u64,
	sequence: u64,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> (ok: bool, intent: Store_Intent) {
	count := model.documents.count.(u64);
	if (
		!writer_epoch || !sequence || !operation.count || !model.session.count || !model.accepted_frontier.count
		|| count > limits.elements || count > limits.transaction_bytes / size_of(Store_Intent_Document)
	) {
		return false, {};
	}


	measure := Store_Intent_Copy.{limit = limits.transaction_bytes - count * size_of(Store_Intent_Document)};
	copy_store_intent(*measure, model, operation, writer_epoch, sequence, []);
	if measure.failed || measure.used > S64_MAX.(u64) {
		return false, {};
	}


	documents_ok, documents := try_output_array(allocator, count.(s64), Store_Intent_Document);
	if !documents_ok {
		return false, {};
	}


	bytes_ok, bytes := try_output_array(allocator, measure.used.(s64), u8);
	if !bytes_ok {
		free(documents.data,, allocator);
		return false, {};
	}


	copy := Store_Intent_Copy.{bytes = bytes, limit = measure.used};
	intent := copy_store_intent(*copy, model, operation, writer_epoch, sequence, documents);
	intent.backing = bytes;
	intent.allocator = allocator;
	if copy.failed || copy.used != measure.used {
		free_store_intent(*intent);
		return false, {};
	}


	return true, intent;
}

free_store_intent :: (intent: *Store_Intent) {
	free(intent.documents.data,, intent.allocator);
	free(intent.backing.data,, intent.allocator);
	intent.* = {};
}

copy_store_intent :: (
	copy: *Store_Intent_Copy,
	model: *Provider_Model,
	operation: Operation_ID,
	writer_epoch: u64,
	sequence: u64,
	documents: []Store_Intent_Document
) -> Store_Intent {
	intent := Store_Intent.{
		writer_epoch = writer_epoch,
		sequence = sequence,
		session = xx copy_store_intent_bytes(copy, xx model.session),
		operation = xx copy_store_intent_bytes(copy, xx operation),
		frontier = copy_store_intent_bytes(copy, model.accepted_frontier),
		documents = documents
	};
	for model.documents {
		document := copy_store_intent_document(copy, model, it);
		if documents.count {
			documents[it_index] = document;
		}

		if copy.failed {
			break;
		}
	}


	return intent;
}

copy_store_intent_document :: (copy: *Store_Intent_Copy, model: *Provider_Model, state: *Document_State) -> Store_Intent_Document {
	document := Store_Intent_Document.{
		identity = copy_store_intent_bytes(copy, state.document),
		path = {state.binding.absolute_path.encoding, copy_store_intent_bytes(copy, state.binding.absolute_path.code_units)},
		policy_version = state.binding.provider_policy_version,
		disk_kind = state.disk.kind,
		has_recovery = state.has_overlay
	};
	if state.disk.kind == .UNAVAILABLE {
		copy.failed = true;
		return {};
	}


	if state.disk.kind == .PRESENT || state.disk.kind == .ABSENT {
		if state.disk.kind == .PRESENT {
			document.disk_source = copy_store_intent_source(copy, state.disk.source);
		}

		document.disk_context = copy_store_intent_context(copy, model, state.disk.syntax_context);
		provenance := state.disk.provenance;
		provenance.provider_identity = copy_store_intent_bytes(copy, provenance.provider_identity);
		provenance.observation_token = copy_store_intent_bytes(copy, provenance.observation_token);
		provenance.consistency.provider_namespace = copy_store_intent_bytes(copy, provenance.consistency.provider_namespace);
		provenance.consistency.capture_token = copy_store_intent_bytes(copy, provenance.consistency.capture_token);
		document.disk_provenance = provenance;
	}

	if state.has_overlay {
		document.recovery_source = copy_store_intent_source(copy, state.overlay.source);
		document.recovery_context = copy_store_intent_context(copy, model, state.overlay.syntax_context);
		document.installation = copy_store_intent_bytes(copy, state.overlay.installation_revision);
	}

	return document;
}

copy_store_intent_context :: (copy: *Store_Intent_Copy, model: *Provider_Model, identity: []u8) -> Store_Intent_Context {
	admitted := find_context(model, identity);
	if !admitted {
		copy.failed = true;
		return {};
	}


	return {copy_store_intent_bytes(copy, admitted.identity), copy_store_intent_bytes(copy, admitted.descriptor)};
}

copy_store_intent_source :: (copy: *Store_Intent_Copy, source: *Source_Backing) -> Store_Intent_Source {
	if !source {
		copy.failed = true;
		return {};
	}


	return {copy_store_intent_bytes(copy, source.revision), copy_store_intent_bytes(copy, source.bytes)};
}

copy_store_intent_bytes :: (copy: *Store_Intent_Copy, bytes: []u8) -> []u8 {
	if copy.failed || !bytes.count {
		return [];
	}


	if bytes.count.(u64) > copy.limit - copy.used {
		copy.failed = true;
		return [];
	}


	start := copy.used;
	copy.used += bytes.count.(u64);
	if !copy.bytes.data {
		return [];
	}


	destination := copy.bytes.data + start;
	memcpy(destination, bytes.data, bytes.count);
	return {bytes.count, destination};
}
