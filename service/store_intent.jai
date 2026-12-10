#if TEST_HOOKS {
	test_capture_store_intent :: capture_store_intent;
	test_free_store_intent :: free_store_intent;
	test_encode_store_intent_source :: encode_store_intent_source;
	test_encode_store_intent_context :: encode_store_intent_context;
}

#scope_module

Store_Intent_Source :: struct {
	revision:	[]u8;
	bytes:		[]u8;
}

Store_Intent_Context :: struct {
	identity:	[]u8;
	descriptor:	[]u8;
}

Store_Intent_Artifact :: struct {
	kind:	Store_Wire_Kind;
	text:	string;
	key:	Digest_128;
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
	return ok, (ifx ok then Store_Intent_Artifact.{.SOURCE, text, key} else .{});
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
	return ok, (ifx ok then Store_Intent_Artifact.{.CONTEXT, text, key} else .{});
}

Store_Intent_Document :: struct {
	identity:			[]u8;
	path:				Path_Value;
	policy_version:		u32;
	disk_kind:			type_of(Disk_State.kind);
	disk_source:		Store_Intent_Source;
	disk_context:		Store_Intent_Context;
	disk_provenance:		Observation_Provenance;
	has_recovery:		bool;
	recovery_source:		Store_Intent_Source;
	recovery_context:	Store_Intent_Context;
	installation:		[]u8;
}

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

Store_Intent_Copy :: struct {
	bytes:	[]u8;
	used:	u64;
	limit:	u64;
	failed:	bool;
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