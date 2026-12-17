/*
A well-formed record is not necessarily the record this store can use.
Binding payloads to their namespace, workspace, and source evidence prevents structurally valid bytes from being mistaken for the result of a different project or revision.

This layer defines the schemas and assembles the logical records used for commits and bootstrap.
The wire layer checks representation; the platform backend owns the mechanics of opening, staging, and installing files.
*/

// Supplies the namespace and policy evidence that a valid wire record cannot establish by itself.
// Checking this binding keeps callers from accepting a decodable artifact belonging to a different workspace or provider, even when its format and digest checks pass.
Store_Record_Binding :: struct {
	store_namespace:			[]u8;
	workspace:					[]u8;
	provider_namespace:			[]u8;
	document_policy_version:	u32;
}

STORE_PROFILE :: "jai-cache-store/1";
STORE_TEXT_SCHEMA :: "jai-cache-store-text/1";

decode_store_record :: (
	input: string,
	kind: Store_Wire_Kind,
	limits: Store_Wire_Limits = {},
	allocator: Allocator = context.allocator,
	binding: *Store_Record_Binding = null
) -> bool, Store_Wire_Decoded {
	schema := store_record_schema(kind);
	if !schema {
		return false, {};
	}


	ok, decoded := decode_store_wire(input, kind, schema, limits, allocator);
	if !ok {
		return false, {};
	}


	if !validate_store_record(kind, decoded.values, binding, limits) {
		free_store_wire_decoded(*decoded);
		return false, {};
	}


	return true, decoded;
}

encode_store_record :: (
	kind: Store_Wire_Kind,
	values: []Store_Wire_Value,
	limits: Store_Wire_Limits = {},
	allocator: Allocator = context.allocator,
	binding: *Store_Record_Binding = null
) -> (ok: bool, text: string, key: Digest_128) {
	schema := store_record_schema(kind);
	if !schema {
		return false, "", {};
	}


	ok, text, key := encode_store_wire(kind, schema, values, limits, allocator);
	if !ok {
		return false, "", {};
	}


	if !validate_store_record(kind, values, binding, limits) {
		free(text.data,, allocator);
		return false, "", {};
	}


	return true, text, key;
}

#scope_module

// Records a published source state so readers can reconstruct and verify a committed snapshot.
Store_Source_Commit :: struct {
	commit:			[]u8;
	predecessor:	[]u8;
	head:			[]u8;
	manifest:		Digest_128;
	frontier:		[]u8;
	generation:		u64;
	writer_epoch:	u64;
	sequence:		u64;
}

// Describes the ordering relationship used when comparing stored commits.
Store_Commit_Order :: enum u8 {
	READY;				// The proposal satisfies the current ordering preconditions.
	ALREADY_COMMITTED;	// The authoritative head already records the same commit.
	STALE;				// The proposal predates the authoritative state.
	CONFLICT;			// Competing commit evidence does not describe the same state.
	INVALID;			// The inputs cannot represent a valid commit ordering.
}

// Groups the records needed to establish or inspect a store's initial state.
Store_Bootstrap_Records :: struct {
	descriptor:		string;
	descriptor_key:	Digest_128;
	manifest:		string;
	manifest_key:	Digest_128;
	head:			string;
}

store_descriptor_values :: (binding: *Store_Record_Binding) -> [8]Store_Wire_Value {
	return Store_Wire_Value.[
		{type = .RECORD},
		{type = .BYTES, bytes = xx STORE_PROFILE},
		{type = .BYTES, bytes = binding.store_namespace},
		{type = .KEY, bytes = binding.workspace},
		{type = .BYTES, bytes = binding.provider_namespace},
		{type = .UNSIGNED, number = binding.document_policy_version},
		{type = .ENUM},
		{type = .BYTES, bytes = xx STORE_TEXT_SCHEMA},
	];
}

store_empty_manifest_values :: (
	binding: *Store_Record_Binding,
	commit: []u8,
	writer_epoch: u64,
	key: *Digest_128,
	length: u64
) -> [14]Store_Wire_Value {
	_, schema := store_wire_names(.DESCRIPTOR);
	return Store_Wire_Value.[
		{type = .RECORD},
		{type = .BYTES, bytes = binding.store_namespace},
		{type = .RECORD},
		{type = .ENUM, number = Store_Wire_Kind.DESCRIPTOR.(u64)},
		{type = .BYTES, bytes = xx schema},
		{type = .KEY, bytes = key.bytes},
		{type = .UNSIGNED, number = length},
		{type = .KEY, bytes = commit},
		{type = .NULL},
		{type = .UNSIGNED, number = writer_epoch},
		{type = .UNSIGNED},
		{type = .NULL},
		{type = .ARRAY},
		{type = .ARRAY},
	];
}

store_head_values :: (
	binding: *Store_Record_Binding,
	commit: []u8,
	generation: u64,
	key: *Digest_128,
	length: u64
) -> [9]Store_Wire_Value {
	_, schema := store_wire_names(.MANIFEST);
	return Store_Wire_Value.[
		{type = .RECORD},
		{type = .BYTES, bytes = binding.store_namespace},
		{type = .KEY, bytes = commit},
		{type = .UNSIGNED, number = generation},
		{type = .RECORD},
		{type = .ENUM, number = Store_Wire_Kind.MANIFEST.(u64)},
		{type = .BYTES, bytes = xx schema},
		{type = .KEY, bytes = key.bytes},
		{type = .UNSIGNED, number = length},
	];
}

#if TEST_HOOKS {
	#scope_export
	test_store_encode_bootstrap :: store_encode_bootstrap;
	test_store_free_bootstrap :: store_free_bootstrap;
	test_store_source_commit_order :: store_source_commit_order;
	#scope_module
}

store_source_commit_order :: (
	current: Store_Source_Commit,
	proposal: Store_Source_Commit,
	active_writer_epoch: u64,
	authorised_takeover: bool
) -> Store_Commit_Order {
	if (
		!current.generation || !current.writer_epoch || !current.commit.count || !current.head.count
		|| !proposal.generation || !proposal.sequence || !proposal.frontier.count
		|| !proposal.commit.count || !proposal.head.count || !active_writer_epoch
		|| proposal.writer_epoch != active_writer_epoch
	) {
		return .INVALID;
	}


	if (
		proposal.writer_epoch < current.writer_epoch
		|| (proposal.writer_epoch > current.writer_epoch && !authorised_takeover)
	) {
		return .STALE;
	}


	if bytes_equal(proposal.commit, current.commit) {
		if bytes_equal(proposal.head, current.head) && proposal.manifest == current.manifest {
			return .ALREADY_COMMITTED;
		}


		return .CONFLICT;
	}


	if proposal.writer_epoch == current.writer_epoch {
		if proposal.sequence < current.sequence {
			return .STALE;
		}


		if proposal.sequence == current.sequence {
			return .CONFLICT;
		}
	}


	if current.generation == U64_MAX || proposal.generation != current.generation + 1 {
		return .STALE;
	}


	if !bytes_equal(proposal.predecessor, current.commit) {
		return .STALE;
	}


	return .READY;
}

store_free_bootstrap :: (records: *Store_Bootstrap_Records, allocator: Allocator = context.allocator) {
	free(records.descriptor.data,, allocator);
	free(records.manifest.data,, allocator);
	free(records.head.data,, allocator);
	records.* = {};
}

store_encode_bootstrap :: (
	binding: *Store_Record_Binding,
	writer_epoch: u64,
	limits: Store_Limits,
	allocator: Allocator = context.allocator
) -> (ok: bool, records: Store_Bootstrap_Records) {
	if !writer_epoch || limits.files < 4 || !valid_store_binding(binding) {
		return false, {};
	}


	epoch := epoch_bytes_le(writer_epoch);
	nonce := epoch_bytes_le(1);
	key_ok, commit := try_output_key(allocator, "store-commit", binding.store_namespace, epoch, nonce);
	if !key_ok {
		return false, {};
	}


	defer free(commit.data,, allocator);

	wire := limits.wire;
	if commit.count.(u64) > wire.transaction_bytes {
		return false, {};
	}


	wire.transaction_bytes -= commit.count.(u64);
	wire.file_bytes = min(wire.file_bytes, wire.manifest_bytes);
	records: Store_Bootstrap_Records;
	defer {
		if !records.head.count {
			store_free_bootstrap(*records, allocator);
		}
	}

	descriptor := store_descriptor_values(binding);
	descriptor_ok, descriptor_text, descriptor_key := encode_store_record(.DESCRIPTOR, descriptor, wire, allocator, binding);
	if !descriptor_ok {
		return false, {};
	}


	records.descriptor = descriptor_text;
	records.descriptor_key = descriptor_key;
	wire.transaction_bytes -= descriptor_text.count.(u64);
	manifest := store_empty_manifest_values(binding, commit, writer_epoch, *descriptor_key, descriptor_text.count.(u64));
	manifest_ok, manifest_text, manifest_key := encode_store_record(.MANIFEST, manifest, wire, allocator, binding);
	if !manifest_ok {
		return false, {};
	}


	records.manifest = manifest_text;
	records.manifest_key = manifest_key;
	wire.transaction_bytes -= manifest_text.count.(u64);
	head := store_head_values(binding, commit, 1, *manifest_key, manifest_text.count.(u64));
	head_ok, head_text := encode_store_record(.HEAD, head, wire, allocator, binding);
	if !head_ok {
		return false, {};
	}


	sizes := u64.[descriptor_text.count.(u64), descriptor_text.count.(u64), manifest_text.count.(u64), head_text.count.(u64)];
	remaining := limits.disk_bytes;
	for sizes {
		if it > remaining {
			free(head_text.data,, allocator);
			return false, {};
		}


		remaining -= it;
	}


	records.head = head_text;
	return true, records;
}

store_key_schema := Store_Wire_Schema.{type = .KEY};
store_bytes_schema := Store_Wire_Schema.{type = .BYTES};
store_u64_schema := Store_Wire_Schema.{type = .UNSIGNED};
store_u32_schema := Store_Wire_Schema.{type = .UNSIGNED, unsigned_max = 0xFFFF_FFFF};
store_time_schema := Store_Wire_Schema.{type = .SIGNED};
store_optional_key_schema := Store_Wire_Schema.{type = .KEY, nullable = true};

store_kind_schema := Store_Wire_Schema.{type = .ENUM, tags = ["DESCRIPTOR", "SOURCE", "CONTEXT", "RECOVERY", "DOCUMENT", "MANIFEST", "HEAD"]};
store_ownership_schema := Store_Wire_Schema.{type = .ENUM, tags = ["WORKSPACE_EXCLUSIVE"]};
store_action_schema := Store_Wire_Schema.{type = .ENUM, tags = ["CLEAR_HISTORY", "CLEAR_RECOVERY", "CLEAR_ALL", "EXPIRE", "REINITIALISE"]};
store_history_origin_schema := Store_Wire_Schema.{type = .ENUM, tags = ["DISK", "OVERLAY"]};

store_ref_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"kind", *store_kind_schema},
		{"schema", *store_bytes_schema},
		{"key", *store_key_schema},
		{"wire_bytes", *store_u64_schema},
	]
};
store_stamp_origin_schema := Store_Wire_Schema.{
	type = .VARIANT,
	arms = [
		{"SOURCE", Store_Wire_Field.[{"session", *store_key_schema}, {"operation", *store_key_schema}]},
		{"BOOTSTRAP", []},
		{"MAINTENANCE", Store_Wire_Field.[{"action", *store_action_schema}, {"host_confirmation", *store_bytes_schema}]},
	]
};
store_stamp_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"writer_epoch", *store_u64_schema},
		{"source_sequence", *store_u64_schema},
		{"origin", *store_stamp_origin_schema},
	]
};
store_provenance_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"origin", *store_stamp_schema},
		{"installation_revision", *store_key_schema},
		{"accepted_frontier", *store_key_schema},
	]
};
store_consistency_schema := Store_Wire_Schema.{
	type = .VARIANT,
	arms = [
		{"IMMUTABLE_CAPTURE", []},
		{"COHERENT_CAPTURE", Store_Wire_Field.[{"provider_namespace", *store_bytes_schema}, {"capture_token", *store_bytes_schema}]},
	]
};
store_observation_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"provider_identity", *store_bytes_schema},
		{"observation_token", *store_bytes_schema},
		{"consistency", *store_consistency_schema},
	]
};
store_disk_state_schema := Store_Wire_Schema.{
	type = .VARIANT,
	arms = [
		{"UNKNOWN", []},
		{"ABSENT", Store_Wire_Field.[{"context", *store_ref_schema}, {"provenance", *store_observation_schema}]},
		{"PRESENT", Store_Wire_Field.[{"source", *store_ref_schema}, {"context", *store_ref_schema}, {"provenance", *store_observation_schema}]},
	]
};
store_disk_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"stamp", *store_stamp_schema},
		{"state", *store_disk_state_schema},
	]
};
store_recovery_slot_schema := Store_Wire_Schema.{
	type = .VARIANT,
	arms = [
		{"EMPTY", Store_Wire_Field.[{"stamp", *store_stamp_schema}]},
		{"CANDIDATE", Store_Wire_Field.[{"stamp", *store_stamp_schema}, {"candidate", *store_ref_schema}]},
	]
};
store_binding_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"document", *store_key_schema},
		{"absolute_path", *store_key_schema},
		{"provider_policy_version", *store_u32_schema},
	]
};
store_history_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"document", *store_key_schema},
		{"source", *store_ref_schema},
		{"context", *store_ref_schema},
		{"origin", *store_history_origin_schema},
		{"created_unix_seconds", *store_time_schema},
	]
};
store_documents_schema := Store_Wire_Schema.{
	type = .ARRAY,
	element = *store_ref_schema,
};
store_histories_schema := Store_Wire_Schema.{
	type = .ARRAY,
	element = *store_history_schema,
};

stored_descriptor_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"profile", *store_bytes_schema},
		{"store_namespace", *store_bytes_schema},
		{"workspace", *store_key_schema},
		{"provider_namespace", *store_bytes_schema},
		{"document_policy_version", *store_u32_schema},
		{"ownership", *store_ownership_schema},
		{"wire_schema", *store_bytes_schema},
	]
};

stored_source_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"source_revision", *store_key_schema},
		{"source_bytes", *store_bytes_schema},
	]
};
stored_context_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"context", *store_key_schema},
		{"descriptor", *store_key_schema},
	]
};
stored_recovery_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"workspace", *store_key_schema},
		{"document", *store_key_schema},
		{"source", *store_ref_schema},
		{"context", *store_ref_schema},
		{"provenance", *store_provenance_schema},
		{"created_unix_seconds", *store_time_schema},
	]
};
stored_document_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"document", *store_key_schema},
		{"binding", *store_binding_schema},
		{"disk", *store_disk_schema},
		{"recovery", *store_recovery_slot_schema},
	]
};
stored_manifest_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"store_namespace", *store_bytes_schema},
		{"descriptor", *store_ref_schema},
		{"commit", *store_key_schema},
		{"previous_commit", *store_optional_key_schema},
		{"writer_epoch", *store_u64_schema},
		{"source_sequence", *store_u64_schema},
		{"accepted_frontier", *store_optional_key_schema},
		{"documents", *store_documents_schema},
		{"history", *store_histories_schema},
	]
};
stored_head_schema := Store_Wire_Schema.{
	type = .RECORD,
	fields = [
		{"store_namespace", *store_bytes_schema},
		{"commit", *store_key_schema},
		{"generation", *store_u64_schema},
		{"manifest", *store_ref_schema},
	]
};

store_record_schema :: (kind: Store_Wire_Kind) -> *Store_Wire_Schema {
	if kind == {
		case .DESCRIPTOR;	return *stored_descriptor_schema;
		case .SOURCE;		return *stored_source_schema;
		case .CONTEXT;		return *stored_context_schema;
		case .RECOVERY;		return *stored_recovery_schema;
		case .DOCUMENT;		return *stored_document_schema;
		case .MANIFEST;		return *stored_manifest_schema;
		case .HEAD;			return *stored_head_schema;
	}


	return null;
}

validate_store_record :: (kind: Store_Wire_Kind, values: []Store_Wire_Value, binding: *Store_Record_Binding, limits: Store_Wire_Limits) -> bool {
	if kind == .SOURCE {
		return stored_source_matches(values[1].bytes, values[2].bytes);
	}


	if kind == .CONTEXT {
		failure := validate_context_registration(values[1].bytes, values[2].bytes, allow_other_build = true);
		return failure == .NONE;
	}


	if !binding || !binding.store_namespace.count || !binding.workspace.count || !binding.provider_namespace.count {
		return false;
	}


	if kind == {
		case .DESCRIPTOR;
			return values[1].bytes.(string) == STORE_PROFILE
				&& bytes_equal(values[2].bytes, binding.store_namespace)
				&& bytes_equal(values[3].bytes, binding.workspace)
				&& bytes_equal(values[4].bytes, binding.provider_namespace)
				&& values[5].number == binding.document_policy_version
				&& values[7].bytes.(string) == STORE_TEXT_SCHEMA;

		case .RECOVERY;
			cursor := 3;
			return bytes_equal(values[1].bytes, binding.workspace)
				&& stored_document_matches(values[2].bytes, binding)
				&& stored_ref_matches(values, *cursor, .SOURCE, limits)
				&& stored_ref_matches(values, *cursor, .CONTEXT, limits)
				&& stored_recovery_provenance_matches(values, *cursor, binding)
				&& stored_time_valid(values[cursor].number);

		case .DOCUMENT;
			return stored_document_record_matches(values, binding, limits);

		case .MANIFEST;
			return stored_manifest_matches(values, binding, limits);

		case .HEAD;
			cursor := 4;
			return bytes_equal(values[1].bytes, binding.store_namespace)
				&& stored_commit_epoch(values[2].bytes, binding.store_namespace) != 0
				&& values[3].number != 0
				&& stored_ref_matches(values, *cursor, .MANIFEST, limits);
	}


	return false;
}

stored_ref_matches :: (values: []Store_Wire_Value, cursor: *s64, kind: Store_Wire_Kind, limits: Store_Wire_Limits) -> bool {
	_, schema := store_wire_names(kind);
	if !schema.count {
		return false;
	}


	maximum := limits.file_bytes;
	if kind == .DESCRIPTOR || kind == .HEAD || kind == .MANIFEST {
		maximum = min(maximum, limits.manifest_bytes);
	}

	start := cursor.*;
	cursor.* += 5;

	return values[start + 1].number == kind.(u64)
		&& values[start + 2].bytes.(string) == schema
		&& values[start + 3].bytes.count == size_of(Digest_128)
		&& values[start + 4].number > 0 && values[start + 4].number <= maximum;
}

stored_time_valid :: (number: u64) -> bool {
	return number <= STORE_WIRE_MAX || number == U64_MAX;
}

stored_document_matches :: (document: []u8, binding: *Store_Record_Binding) -> bool {
	fields: [3][]u8;
	ok, key := parse_key_into(document, fields);
	version := epoch_bytes_le(binding.document_policy_version);

	return ok && key.tag.(string) == "document" && key.fields.count == fields.count
		&& bytes_equal(fields[0], binding.provider_namespace)
		&& bytes_equal(fields[1], {data = version.data, count = 4}) && fields[2].count > 0;
}

stored_provider_key_matches :: (bytes: []u8, tag: string, binding: *Store_Record_Binding, field_count: s64) -> bool {
	fields: [4][]u8;
	ok, key := parse_key_into(bytes, fields);
	if !ok || key.tag.(string) != tag || key.fields.count != field_count || !bytes_equal(fields[0], binding.provider_namespace) {
		return false;
	}


	return ifx field_count == 3
		then fields[1].count > 0 && read_store_u64(fields[2]) != 0
		else fields[1].count > 0 && stored_document_matches(fields[2], binding) && fields[3].count > 0;
}

read_store_u64 :: (bytes: []u8) -> u64 {
	if bytes.count != 8 {
		return 0;
	}


	value: u64;
	for bytes {
		value |= it.(u64) << (8 * it_index);
	}

	return value;
}

stored_commit_epoch :: (bytes: []u8, namespace: []u8) -> u64 {
	fields: [3][]u8;
	ok, key := parse_key_into(bytes, fields);
	if !ok || key.tag.(string) != "store-commit" || key.fields.count != fields.count || !bytes_equal(fields[0], namespace) || !read_store_u64(fields[2]) {
		return 0;
	}


	return read_store_u64(fields[1]);
}

stored_stamp_matches :: (values: []Store_Wire_Value, cursor: *s64) -> bool {
	start := cursor.*;
	epoch := values[start + 1].number;
	sequence := values[start + 2].number;
	origin := values[start + 3].number;
	cursor.* += 4;
	if !epoch {
		return false;
	}


	if origin == 1 {
		return sequence == 0;
	}


	cursor.* += 2;
	if origin == 0 {
		return sequence > 0 && values[start + 4].bytes.count > 0 && values[start + 5].bytes.count > 0;
	}


	return values[start + 5].bytes.count > 0;
}

stored_recovery_provenance_matches :: (values: []Store_Wire_Value, cursor: *s64, binding: *Store_Record_Binding) -> bool {
	cursor.* += 1;
	if !stored_stamp_matches(values, cursor) {
		return false;
	}


	start := cursor.*;
	cursor.* += 2;
	return stored_provider_key_matches(values[start].bytes, "provider-revision", binding, 4)
		&& stored_provider_key_matches(values[start + 1].bytes, "provider-frontier", binding, 3);
}

stored_observation_matches :: (values: []Store_Wire_Value, cursor: *s64, binding: *Store_Record_Binding) -> bool {
	start := cursor.*;
	cursor.* += 4;
	if !values[start + 1].bytes.count || !values[start + 2].bytes.count {
		return false;
	}


	if values[start + 3].number == 0 {
		return true;
	}


	cursor.* += 2;
	return bytes_equal(values[start + 4].bytes, binding.provider_namespace) && values[start + 5].bytes.count > 0;
}

stored_document_record_matches :: (values: []Store_Wire_Value, binding: *Store_Record_Binding, limits: Store_Wire_Limits) -> bool {
	if !stored_document_matches(values[1].bytes, binding) || !bytes_equal(values[1].bytes, values[3].bytes) || values[5].number != binding.document_policy_version {
		return false;
	}


	path_fields: [2][]u8;
	ok, path := parse_key_into(values[4].bytes, path_fields);
	if !ok || path.tag.(string) != "path" || path.fields.count != path_fields.count || !stored_path_is_absolute(path_fields[0], path_fields[1]) {
		return false;
	}


	cursor := 7;
	if !stored_stamp_matches(values, *cursor) {
		return false;
	}


	disk_state := values[cursor].number;
	cursor += 1;
	if disk_state == 2 && !stored_ref_matches(values, *cursor, .SOURCE, limits) {
		return false;
	}


	if disk_state && (!stored_ref_matches(values, *cursor, .CONTEXT, limits) || !stored_observation_matches(values, *cursor, binding)) {
		return false;
	}


	recovery_state := values[cursor].number;
	cursor += 1;
	return stored_stamp_matches(values, *cursor) && (!recovery_state || stored_ref_matches(values, *cursor, .RECOVERY, limits));
}

stored_manifest_matches :: (values: []Store_Wire_Value, binding: *Store_Record_Binding, limits: Store_Wire_Limits) -> bool {
	cursor := 2;
	if !bytes_equal(values[1].bytes, binding.store_namespace) || !stored_ref_matches(values, *cursor, .DESCRIPTOR, limits) {
		return false;
	}


	commit := values[cursor].bytes;
	previous := values[cursor + 1];
	epoch := values[cursor + 2].number;
	frontier := values[cursor + 4];
	if !epoch || stored_commit_epoch(commit, binding.store_namespace) != epoch {
		return false;
	}


	if previous.type != .NULL && (!stored_commit_epoch(previous.bytes, binding.store_namespace) || bytes_equal(previous.bytes, commit)) {
		return false;
	}


	if frontier.type != .NULL && !stored_provider_key_matches(frontier.bytes, "provider-frontier", binding, 3) {
		return false;
	}


	documents := values[cursor + 5].number;
	cursor += 6;
	for 0..documents.(s64) - 1 {
		if !stored_ref_matches(values, *cursor, .DOCUMENT, limits) {
			return false;
		}
	}


	history := values[cursor].number;
	cursor += 1;
	previous_entry: []Store_Wire_Value;
	for 0..history.(s64) - 1 {
		start := cursor;
		cursor += 2;
		if (
			!stored_document_matches(values[start + 1].bytes, binding)
			|| !stored_ref_matches(values, *cursor, .SOURCE, limits)
			|| !stored_ref_matches(values, *cursor, .CONTEXT, limits)
			|| !stored_time_valid(values[cursor + 1].number)
		) {
			return false;
		}


		cursor += 2;
		entry: []Store_Wire_Value = {data = values.data + start, count = cursor - start};
		if previous_entry.count && compare_stored_history(previous_entry, entry) >= 0 {
			return false;
		}


		previous_entry = entry;
	}


	return true;
}

#scope_export

store_reference_matches :: (reference: []Store_Wire_Value, kind: Store_Wire_Kind, wire_bytes: u64, key: Digest_128) -> bool {
	cursor := 0;
	if (
		reference.count != 5 || reference[0].type != .RECORD || reference[1].type != .ENUM || reference[2].type != .BYTES
		|| reference[3].type != .KEY || reference[4].type != .UNSIGNED || !stored_ref_matches(reference, *cursor, kind, {})
	) {
		return false;
	}


	return reference[4].number == wire_bytes && bytes_equal(reference[3].bytes, key.bytes);
}

store_document_order_valid :: (previous: []u8, current: []u8) -> bool {
	return current.count > 0 && (!previous.count || compare_canonical(previous, current) < 0);
}

#scope_module

compare_stored_history :: (left: []Store_Wire_Value, right: []Store_Wire_Value) -> s64 {
	for left {
		other := right[it_index];
		order := compare_canonical(it.bytes, other.bytes);
		if order {
			return order;
		}


		if it.number != other.number {
			return ifx it.number < other.number then -1 else 1;
		}
	}


	return 0;
}

stored_path_is_absolute :: (encoding: []u8, bytes: []u8) -> bool {
	if encoding.(string) == "POSIX_BYTES" {
		return bytes.count > 0 && bytes[0] == "/" && path_is_valid({encoding = .POSIX_BYTES, code_units = bytes});
	}


	if encoding.(string) == "WINDOWS_UTF16LE" {
		return path_is_valid({encoding = .WINDOWS_UTF16LE, code_units = bytes}) && store_windows_absolute(bytes);
	}


	return false;
}

store_windows_absolute :: (bytes: []u8) -> bool {
	if bytes.count < 6 {
		return false;
	}


	drive := bytes[0] | 32;
	return (
		drive >= "a" && drive <= "z"
		&& bytes[1] == 0 && bytes[2] == ":"
		&& bytes[3] == 0
		&& (
			bytes[4] == "\\" || bytes[4] == "/"
		) && bytes[5] == 0
	) || (
		bytes[0] == "\\" && bytes[1] == 0
		&& bytes[2] == "\\" && bytes[3] == 0
	);
}

stored_source_matches :: (revision: []u8, source: []u8) -> bool {
	fields: [3][]u8;
	ok, key := parse_key_into(revision, fields);
	if !ok || key.tag.(string) != "source" || key.fields.count != fields.count {
		return false;
	}


	count := epoch_bytes_le(source.count.(u64));
	digest := digest_128(source);
	return fields[0].(string) == "\x01\x00\x00\x00"
		&& bytes_equal(fields[1], count)
		&& bytes_equal(fields[2], digest.bytes);
}
