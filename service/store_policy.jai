/*
Persistence is a policy choice, not a condition for parsing.
Keeping the choice and its limits explicit lets sessions distinguish a disabled or rejected store
from an ordinary cache miss, without weakening the live service contract.

The registry resolves selectors and bounds for admission and maintenance.
Recovery records retain the evidence needed to assess continuity rather than assuming that an artifact found on disk belongs to the current session.
*/

// Defines the effective storage bounds used during admission, scanning, and cleanup.
Store_Limits :: struct {
	using wire:	Store_Wire_Limits;
	disk_bytes:	u64 = STORE_WIRE_MAX;
	files:		u64 = STORE_WIRE_MAX;
}

// Carries caller-selected bounds before policy resolves them into effective limits.
Store_Limit_Request :: struct {
	file_bytes			:= -1;
	manifest_bytes		:= -1;
	line_bytes			:= -1;
	value_bytes			:= -1;
	key_bytes			:= -1;
	records				:= -1;
	elements			:= -1;
	depth				:= -1;
	decoded_bytes		:= -1;
	transaction_bytes	:= -1;
	disk_bytes			:= -1;
	files				:= -1;
}

// States the failure model a caller expects publication to withstand.
Store_Guarantee :: enum {
	PROCESS_ATOMIC;		// Process interruption leaves an old or new complete head.
	POWER_LOSS_DURABLE;	// Requires durability across power loss.
}

// Identifies the ownership contract required before a process can modify the store.
Store_Ownership :: enum {
	WORKSPACE_EXCLUSIVE; // The store root belongs to one workspace.
}

// States whether opening a store is allowed to repair it implicitly.
Store_Repair :: enum {
	DISABLED; // Do not repair existing state implicitly.
}

STORE_LOCAL_BINDING :: "jai-cache-store-local/1";
STORE_ROOT_NAME :: ".jaiParserCache";
STORE_POLICY_SCHEMA :: "jai-cache-store-policy/1";

// Identifies the registered policy a caller requests without requiring its full resolved settings.
Store_Policy_Selector :: struct {
	policy_schema:	string;
	policy_key:		[]u8;
}

// Combines the validated storage limits and operating guarantees a session will use.
Store_Policy :: struct {
	profile:			string = STORE_PROFILE;
	store_namespace:	[]u8;
	workspace:			[]u8;
	provider_namespace:	[]u8;
	root:				Path_Value;
	enabled			:= true;
	ownership:			Store_Ownership;
	required_guarantee:	Store_Guarantee;
	limits:				Store_Limit_Request;
	recovery_retention:	Store_Retention;
	automatic_repair:	Store_Repair;
	platform_binding:	string = STORE_LOCAL_BINDING;
}

// Pairs policy registration inputs with the information needed to identify the resulting policy.
Store_Policy_Registration :: struct {
	policy:						Store_Policy;
	project_root:				Path_Value;
	authorise_initialisation:	bool;
	reserve_writer_epoch:		(floor: u64, data: *void) -> u64;
	epoch_data:					*void;
	verify_continuity:			(proof: *Store_Continuity_Proof, data: *void) -> bool;
	continuity_data:			*void;
}

// Carries evidence that persisted history belongs to the source state being recovered.
Store_Continuity_Proof :: struct {
	workspace:					[]u8;
	provider_namespace:			[]u8;
	document_policy_version:	u32;
	provider_descriptor:		Provider_Adapter_Descriptor;
	document_bindings:			[]Document_Binding;
}

// Separates the absence of recoverable data from contention, faults, and a usable offer.
Store_Recovery_Outcome :: enum u8 {
	MISS;		// No eligible recovery offer is available.
	OFFERED;	// An eligible recovery offer was returned.
	BUSY;		// Store access is temporarily contended.
	FAULT;		// A store or resource failure prevented recovery lookup.
}

// Keeps the data behind a recovery offer valid after the store read completes.
Store_Owned_Recovery :: struct {
	candidate:		Store_Wire_Decoded;
	source:			Store_Wire_Decoded;
	source_context:	Store_Wire_Decoded;
}

// Presents a recovery candidate without treating it as an already accepted session state.
Recovery_Offer :: struct {
	candidate_key:		Digest_128;
	store_namespace:	[]u8;
	document:			[]u8;
	source_revision:	[]u8;
	source_bytes:		[]u8;
	context_identity:	[]u8;
	context_descriptor:	[]u8;
	provenance:			[]Store_Wire_Value;
	storage:			Store_Owned_Recovery;
	allocator:			Allocator;
}

STORE_MAINTENANCE_SCHEMA :: "jai-cache-store-admin/1";

// Identifies the explicit operation a caller authorizes against existing store contents.
Store_Maintenance_Action :: enum u8 {
	INSPECT;			// Report store state without changing it.
	CLEAR_HISTORY;		// Request removal of retained history.
	CLEAR_RECOVERY;		// Request removal of recovery slots.
	CLEAR_ALL;			// Request clearing all supported cache data.
	REINITIALISE;		// Request a new store generation in place of the old one.
	DELETE_QUARANTINE;	// Delete explicitly selected quarantine data.
}

// Tells a caller how far maintenance progressed and whether anything on disk changed.
Store_Maintenance_State :: enum u8 {
	REJECTED;	// The request did not meet its preconditions.
	NO_CHANGE;	// The operation left the store unchanged.
	COMMITTED;	// The requested state change was committed.
	PARTIAL;	// Some effects occurred, but the operation did not complete as requested.
}

// Carries the action and authorization inputs needed to validate a maintenance request.
Store_Maintenance_Request :: struct {
	version:			string;
	store_namespace:	[]u8;
	expected_commit:	[]u8;
	damage_fingerprint:	[]u8;
	action:				Store_Maintenance_Action;
	quarantine_epochs:	[]u64;
	host_confirmation:	[]u8;
}

// Returns the observed outcome of maintenance, including changes that persisted after a partial operation.
Store_Maintenance_Result :: struct {
	state:				Store_Maintenance_State;
	commit:				[]u8;
	damage_fingerprint:	[]u8;
	cleanup_complete:	bool;
	quarantine_epoch:	u64;
	diagnostics:		Store_Diagnostics;
	pending_owner:		*void;
	allocator:			Allocator;
}

Store_Maintenance_Verifier :: #type (request: *Store_Maintenance_Request, data: *void) -> bool;

// Holds registered policies so session opening can resolve a selector to validated settings.
Store_Policy_Registry :: struct {
	resolve:	(policy_key: []u8, data: *void) -> (found: bool, registration: Store_Policy_Registration);
	data:		*void;
}

// Distinguishes success from validation and registration failures when resolving store policy.
Store_Policy_Status :: enum {
	READY;			// A usable enabled policy was resolved.
	DISABLED;		// The policy or selector deliberately opts out of persistence.
	INVALID;		// Policy fields, paths or placement are invalid.
	LIMIT;			// A policy value violates a configured bound.
	UNSUPPORTED;	// A requested policy option is not supported.
	EXHAUSTED;		// Resources for resolving the policy were unavailable.
}

// Chooses whether recovery stays until explicit discard or becomes eligible on age.
Store_Retention :: union kind: enum {
	UNTIL_HOST_DISCARD;	// Keep eligible data until the host requests discard.
	EXPIRE;				// Apply the expiry policy in this variant's payload.
} {
	.EXPIRE,, max_age_seconds: u64;
}

disabled_store_policy :: () -> Store_Policy_Selector {
	return {STORE_POLICY_SCHEMA, xx "disabled"};
}

free_recovery_offer :: (offer: *Recovery_Offer) {
	store_free_recovery(*offer.storage);
	free(offer.store_namespace.data,, offer.allocator);
	offer.* = {};
}

find_recovery_offer :: (
	service: *Service,
	handle: Handle(.SESSION),
	proof: *Store_Continuity_Proof,
	document: []u8
) -> (outcome: Store_Recovery_Outcome, offer: Recovery_Offer) {
	#if OS == .WINDOWS {
		outcome, offer := find_windows_recovery_offer(service, handle, proof, document);
		return outcome, offer;
	} else {
		return .MISS, {};
	}
}

store_free_recovery :: (recovery: *Store_Owned_Recovery) {
	free_store_wire_decoded(*recovery.candidate);
	free_store_wire_decoded(*recovery.source);
	free_store_wire_decoded(*recovery.source_context);
}

maintain_store :: (
	configuration: Store_Policy_Registration,
	policy_version: u32,
	request: *Store_Maintenance_Request,
	verify: Store_Maintenance_Verifier = null,
	verification_data: *void = null,
	allocator: Allocator = context.allocator
) -> Store_Maintenance_Result {
	#if OS == .WINDOWS {
		return maintain_windows_store(configuration, policy_version, request, verify, verification_data, allocator);
	} else {
		return {diagnostics = store_diagnostics(.UNAVAILABLE)};
	}
}

reconcile_store_maintenance :: (result: *Store_Maintenance_Result) -> bool {
	#if OS == .WINDOWS {
		return reconcile_windows_maintenance(result);
	} else {
		return !result.pending_owner;
	}
}

free_store_maintenance :: (result: *Store_Maintenance_Result) -> bool {
	if result.pending_owner {
		return false;
	}


	free(result.commit.data,, result.allocator);
	free(result.damage_fingerprint.data,, result.allocator);
	result.* = {};
	return true;
}

resolve_store_limits :: (requested: Store_Limit_Request) -> bool, Store_Limits {
	limits: Store_Limits;
	#insert #run store_limit_assignments();

	limits.depth = min(limits.depth, STORE_WIRE_DEPTH_MAX.(u64));
	return true, limits;
}

resolve_store_policy :: (
	policy: Store_Policy,
	project_root: Path_Value,
	policy_version: u32,
	allocator: Allocator = context.allocator
) -> (status: Store_Policy_Status, resolved: Store_Policy, limits: Store_Limits) {
	ok, limits := resolve_store_limits(policy.limits);
	if !ok || policy.ownership != .WORKSPACE_EXCLUSIVE || policy.automatic_repair != .DISABLED {
		return .INVALID, {}, {};
	}


	if !policy.enabled {
		return .DISABLED, policy, limits;
	}


	if policy.profile != STORE_PROFILE || policy.required_guarantee != .PROCESS_ATOMIC || policy.platform_binding != STORE_LOCAL_BINDING {
		return .UNSUPPORTED, {}, {};
	}


	if policy.recovery_retention.kind != .UNTIL_HOST_DISCARD && policy.recovery_retention.kind != .EXPIRE {
		return .INVALID, {}, {};
	}


	if policy.recovery_retention.kind == .EXPIRE && (!policy.recovery_retention.max_age_seconds || policy.recovery_retention.max_age_seconds > STORE_WIRE_MAX) {
		return .INVALID, {}, {};
	}


	if policy.recovery_retention.kind == .EXPIRE {
		return .UNSUPPORTED, {}, {};
	}


	binding := Store_Record_Binding.{policy.store_namespace, policy.workspace, policy.provider_namespace, policy_version};
	if !valid_store_binding(*binding) {
		return .INVALID, {}, {};
	}


	if !store_root_is_clean(project_root) || !store_root_native(project_root.encoding)
		|| (policy.root.code_units.count && !store_root_contained(project_root, policy.root)) {
		return .INVALID, {}, {};
	}


	minimum := store_minimum_fits(*binding, limits, allocator);
	if minimum != .READY {
		return minimum, {}, {};
	}


	resolved := policy;
	root_ok, root := copy_store_root(project_root, policy.root, allocator);
	if !root_ok {
		return .EXHAUSTED, {}, {};
	}


	resolved.root = root;
	return .READY, resolved, limits;
}

// Keeps an unusable clock distinct from a valid assessment that the entry should stay.
store_recovery_age :: (retention: Store_Retention, created: s64, now: s64, protected: bool) -> enum {
	RETAIN;				// Protection or the configured horizon prevents age-based removal.
	TIME_UNAVAILABLE; // The timestamps cannot establish a valid age.
	ELIGIBLE;			// Age permits removal under this retention policy.
} {
	if protected || retention.kind != .EXPIRE {
		return .RETAIN;
	}


	if created < 0 || now < created {
		return .TIME_UNAVAILABLE;
	}


	return ifx retention.max_age_seconds && (now - created).(u64) >= retention.max_age_seconds
		then .ELIGIBLE
		else .RETAIN;
}

#scope_module

valid_store_binding :: (binding: *Store_Record_Binding) -> bool {
	if !binding || !binding.store_namespace.count || !binding.provider_namespace.count {
		return false;
	}


	fields: [2][]u8;
	ok, workspace := parse_key_into(binding.workspace, fields);
	return ok && workspace.tag.(string) == "workspace" && workspace.fields.count == fields.count && fields[0].count > 0 && fields[1].count > 0;
}

#scope_file

STORE_LIMIT_MEMBERS :: #run get_store_limit_members();

get_store_limit_members :: () -> [12]string {
	names: [12]string;
	members := type_info(Store_Limit_Request).members;
	assert(members.count == names.count);
	for members {
		names[it_index] = it.name;
	}
	return names;
}

store_limit_assignments :: () -> string {
	text := "";
	for STORE_LIMIT_MEMBERS {
		text = tprint(
			"%1if requested.%2 < -1 { return false, .{}; }\nif requested.%2 >= 0 { limits.%2 = requested.%2.(u64); }\n",
			text,
			it
		);
	}

	return text;
}

store_root_native :: (encoding: Path_Encoding) -> bool {
	#if OS == .WINDOWS {
		return encoding == .WINDOWS_UTF16LE;
	}


	return encoding == .POSIX_BYTES;
}

store_path_unit :: (path: Path_Value, index: s64) -> u16 {
	return ifx path.encoding == .POSIX_BYTES
		then path.code_units[index].(u16)
		else path.code_units[index * 2].(u16) | (path.code_units[index * 2 + 1].(u16) << 8);
}

store_path_separator :: (path: Path_Value, index: s64) -> bool {
	unit := store_path_unit(path, index);
	return unit == #char "/" || (path.encoding == .WINDOWS_UTF16LE && unit == #char "\\");
}

store_path_width :: (path: Path_Value) -> s64 {
	return ifx path.encoding == .POSIX_BYTES then 1 else 2;
}

store_path_end :: (path: Path_Value) -> s64 {
	end := path.code_units.count / store_path_width(path);
	while end > 0 && store_path_separator(path, end - 1) {
		end -= 1;
	}

	return end;
}

store_root_is_clean :: (path: Path_Value) -> bool {
	tag := ifx path.encoding == .POSIX_BYTES
		then POSIX_BYTES
		else WINDOWS_UTF16LE;
	if !stored_path_is_absolute(xx tag, path.code_units) {
		return false;
	}

	end := store_path_end(path);
	start := ifx path.encoding == .POSIX_BYTES then 1 else 3;
	if path.encoding == .WINDOWS_UTF16LE && store_path_separator(path, 0) {
		start = 2;
		if end <= start || store_path_unit(path, start) == #char "?" {
			return false;
		}
	}


	segments := 0;
	for start..end {
		if it < end && !store_path_separator(path, it) {
			unit := store_path_unit(path, it);
			if path.encoding == .WINDOWS_UTF16LE && (unit == #char ":" || unit == #char "?") {
				return false;
			}


			continue;
		}


		length := it - start;
		if length == 0 && it == end && !segments {
			break;
		}


		if length <= 0 {
			return false;
		}


		last := store_path_unit(path, it - 1);
		if (last == #char "." && (length == 1 || (length == 2 && store_path_unit(path, start) == #char ".")))
			|| (path.encoding == .WINDOWS_UTF16LE && (last == #char "." || last == #char " ")) {
			return false;
		}


		segments += 1;
		start = it + 1;
	}


	return path.encoding != .WINDOWS_UTF16LE || !store_path_separator(path, 0) || segments >= 2;
}

store_root_contained :: (project: Path_Value, root: Path_Value) -> bool {
	if root.encoding != project.encoding || !store_root_is_clean(root) {
		return false;
	}


	end := store_path_end(project);
	if store_path_end(root) <= end || !store_path_separator(root, end) {
		return false;
	}


	for 0..end - 1 {
		if store_path_unit(root, it) != store_path_unit(project, it) && !(store_path_separator(root, it) && store_path_separator(project, it)) {
			return false;
		}
	}


	return true;
}

copy_store_root :: (project: Path_Value, override: Path_Value, allocator: Allocator) -> bool, Path_Value {
	width := store_path_width(project);
	prefix := store_path_end(project) * width;
	suffix := (STORE_ROOT_NAME.count + 1) * width;
	if !override.code_units.count && prefix > S64_MAX - suffix {
		return false, {};
	}

	count := ifx override.code_units.count
		then override.code_units.count
		else prefix + suffix;
	ok, bytes := try_output_array(allocator, count, u8);
	if !ok {
		return false, {};
	}


	if override.code_units.count {
		memcpy(bytes.data, override.code_units.data, count);
	} else {
		memcpy(bytes.data, project.code_units.data, prefix);
		memset(bytes.data + prefix, 0, suffix);
		bytes[prefix] = xx (ifx width == 1 then #char "/" else #char "\\");
		for STORE_ROOT_NAME {
			bytes[prefix + (it_index + 1) * width] = it;
		}
	}

	return true, {encoding = project.encoding, code_units = bytes};
}

store_minimum_fits :: (binding: *Store_Record_Binding, limits: Store_Limits, allocator: Allocator) -> Store_Policy_Status {
	if limits.files < 4 {
		return .LIMIT;
	}


	source_version: [4]u8 = [1, 0, 0, 0];
	zero: [8]u8;
	one := epoch_bytes_le(1);
	digest := digest_128([]);
	source_ok, revision := try_output_key(allocator, "source", source_version, zero, digest.bytes);
	if !source_ok {
		return .EXHAUSTED;
	}


	defer free(revision.data,, allocator);

	commit_ok, commit := try_output_key(allocator, "store-commit", binding.store_namespace, one, one);
	if !commit_ok {
		return .EXHAUSTED;
	}


	defer free(commit.data,, allocator);

	descriptor := store_descriptor_values(binding);
	source := Store_Wire_Value.[
		{type = .RECORD},
		{type = .KEY, bytes = revision},
		{type = .BYTES}
	];
	manifest := store_empty_manifest_values(binding, commit, 1, *digest, 1);
	head := store_head_values(binding, commit, 1, *digest, 1);
	total: u64;
	for kind: Store_Wire_Kind.[.DESCRIPTOR, .SOURCE, .MANIFEST, .HEAD] {
		values: []Store_Wire_Value;
		if kind == {
			case .DESCRIPTOR;	values = descriptor;
			case .SOURCE;		values = source;
			case .MANIFEST;		values = manifest;
			case .HEAD;			values = head;
		}

		fit, length := measure_store_wire(kind, store_record_schema(kind), values, limits.wire);
		if !fit || length > limits.disk_bytes - total {
			return .LIMIT;
		}


		if kind == {
			case .DESCRIPTOR;	manifest[6].number = length;
			case .MANIFEST;		head[8].number = length;
		}

		total += length;
	}


	return .READY;
}
