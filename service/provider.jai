/*
An editor overlay and the last observed disk state answer different questions.
Keeping both branches lets the service select exact source for work without discarding the disk evidence needed when an overlay goes away.

The provider validates each batch before publishing its changes and retains byte backings for captures that outlive later edits.
It stops at source selection; the coordinator decides when to parse, issue tickets, and publish worlds.
*/

// Source provider model (phase 4 step 1): milestone-2 provider admission, document and revision identities, and atomic source batches over separate overlay and disk branches,
//  per CACHE_CONTRACTS.md "Source Event Payloads", "Milestone 2: Provider Admission and Bounded Values" and the source-capture contract.
// It holds source selection only; parsing, worlds and tickets belong to the coordinator.
// Accepted bytes are copied into reference-counted backings, so a capture that retains one keeps it exact after later events.

INTERFACE_VERSION		:: "jai-cache-interface/1";
SOURCE_PROVIDER_SCHEMA	:: "jai-cache-source-provider/1";

// States which path aliases the provider treats as referring to the same document.
Alias_Policy :: struct {
	// Defines whether the provider can coalesce alternative names for a document.
	kind: enum u8 {
		DISTINCT_KEYS;			// Use distinct host-issued document keys without alias resolution.
		HOST_VALIDATED_ALIASES;	// Require host evidence to treat aliases as one document.
	};
	policy_identity: string;
}

// Describes the lease evidence a provider can supply to justify a source observation.
Lease_Capability :: struct {
	// Describes whether the provider can supply lease-backed bytes or only a copy.
	kind: enum u8 {
		COPY_ONLY;					// Admit source by copying its bytes.
		IMMUTABLE_RETAIN_RELEASE;	// Require immutable source with an explicit lease lifetime.
	};
	lease_schema: string;
}

// Declares the provider's path, consistency, and lease contract at admission.
Provider_Adapter_Descriptor :: struct {
	adapter_schema:				string;
	authority_identity:			[]u8;
	document_policy_version:	u32;
	path_platform:				Path_Encoding;	// The provider's required encoding, independent of the host.
	case_alias_link_policy:		Alias_Policy;
	reappearance_policy:		Reappearance_Policy;
	consistency_capabilities:	Consistency_Capability;
	lease_capabilities:			Lease_Capability;
}

// Associates an admitted document identity with the provider binding used to select its source.
Document_Binding :: struct {
	document:					[]u8;
	absolute_path:				Path_Value;
	provider_policy_version:	u32;
}

// Carries candidate source content and identity inputs before the provider admits them.
Source_Input :: struct {
	// Selects how the request supplies the bytes to admit.
	kind: enum u8 {
		INLINE_BYTES;	// Source bytes supplied directly with the input.
		PROVIDER_LEASE;	// Source bytes backed by a provider-managed lease.
	};
	bytes: []u8;
}

// Records the consistency evidence supporting a source observation or selection.
Consistency :: struct {
	// States how the provider guarantees that selected bytes remain usable for capture.
	kind: enum u8 {
		IMMUTABLE_CAPTURE;	// The selected bytes are fixed for the capture lifetime.
		COHERENT_CAPTURE;	// The captured observations share an attested capture token.
	};
	provider_namespace:	[]u8;
	capture_token:		[]u8;
}

// Records where source evidence came from so the provider can distinguish independently observed states.
Observation_Provenance :: struct {
	provider_identity:	[]u8;
	observation_token:	[]u8;
	consistency:		Consistency;
}

// Represents what the host observed on disk without making it the selected document automatically.
Disk_Observation :: struct {
	syntax_context:		[]u8;
	provenance:			Observation_Provenance;

	using payload: union kind: Disk_Observation_Kind {
		.PRESENT,,	present: struct {
			source:				Source_Input;
			source_revision:	[]u8;
		};

		.ABSENT,,	provider_revision: []u8;
	};
}

// States the provider state an operation depends on so stale changes can be rejected.
Expected_Provider_State :: struct {
	// Selects the assertion the provider must check before applying the event.
	kind: enum u8 {
		UNTRACKED; // The document must not already be tracked.
		REVISION; // The current provider revision must match the supplied token.
	};
	revision: []u8;
}

// Captures host confirmation evidence for a transition the provider cannot infer from content alone.
Host_Confirmation :: struct {
	host_authority:				[]u8;
	confirmation_token:			[]u8;
	document:					[]u8;
	expected_provider_state:	Expected_Provider_State;
	action:						Confirmation_Action;

	// Empty means null:
	source_revision:			[]u8;

	recovery_candidate:			[]u8;
}

// Describes a change to an identified source range without requiring a full replacement input.
Range_Edit :: struct {
	start_byte:		u64;
	end_byte:		u64;
	replacement:	[]u8;
}

// Carries one disk, overlay, or confirmation event for staging against document state.
Document_Event :: struct {
	document:						[]u8;
	expected_provider_state:		Expected_Provider_State;
	source_context:					[]u8;
	binding:						*Document_Binding;
	resulting_provider_revision:	[]u8;

	using payload: union kind: Event_Kind {
		.SET_OVERLAY,,		source: Source_Input;

		.EDIT_OVERLAY,,		edit_overlay: struct {
			base_source_revision:	[]u8;
			edits:					[]Range_Edit;
		};

		.OBSERVE_DISK,,		disk: Disk_Observation;

		.ACK_SAVE,,			ack_save: struct {
			disk:						Disk_Observation;
			written_source_revision:	[]u8;
			expected_overlay_revision:	[]u8;
		};

		.RESET_OVERLAY,,	reset_overlay: struct {
			disk:				Disk_Observation;
			host_confirmation:	Host_Confirmation;
		};

		.RESTORE_OVERLAY,,	restore_overlay: struct {
			source:					Source_Input;
			host_confirmation:		Host_Confirmation;
			recovery_candidate:		[]u8;
		};
	};
}

// Describes a context registration to admit alongside the document events that may rely on it.
Context_Registration :: struct {
	identity:	[]u8;
	descriptor:	[]u8;
}

// Groups provider updates into a single admission and commit unit.
Source_Batch :: struct {
	version:			string;
	session:			Session_ID;
	expected_frontier:	[]u8;
	contexts:			[]Context_Registration;
	events:				[]Document_Event;
}

// Identifies the input condition behind a rejected batch or event.
Admission_Reason :: struct {
	// Classifies why admission could not proceed and selects the relevant evidence.
	kind: enum u8 {
		LIMIT;					// An identified input or resource limit was exceeded.
		CONFIGURATION_REQUIRED;	// A required schema or context is not registered.
		CAPABILITY;				// The operation needs a capability not supported by this provider.
		SOURCE_ACQUISITION;		// The requested source backing could not be obtained.
		RESOURCE_EXHAUSTED;		// Resources for staging or admitting the input were unavailable.
	};
	limit:	Limit_Name;
	schema:	string;
}

// Only the arm selected by `code` is meaningful:
// Returns a structured provider error with the context needed to identify the rejected operation.
Operation_Error :: struct {
	code:			Operation_Error_Code;
	path:			[]Path_Step;
	rule:			Argument_Rule;
	scope:			Base_Scope;
	document:		[]u8;
	event_tag:		string;
	admission:		Admission_Reason;
	handle_kind:	Handle_Kind;
}

// Accounts for source bytes while provider operations and retained observations overlap.
Source_Byte_Quota :: struct {
	gate:		Mutex;
	limit:		s64;
	budget:		s64 = NO_CONFIGURED_QUOTA;
	bytes:		s64;
	oversized:	bool;
}

// Keeps exact revision bytes alive independently of the document's current selection.
// Captures and live document branches can share backing; reference and quota accounting let a replaced branch retire without invalidating readers or treating retained bytes as already freed.
Source_Backing :: struct {
	quota:				*Source_Byte_Quota;
	revision:			[]u8;
	bytes:				[]u8;
	references:			s64;
	retired_references:	s64;
	next_retired:		*Source_Backing;
	oversized:			bool;
}

// Retains the accepted disk-side state even when an overlay is currently selected.
Disk_State :: struct {
	// Distinguishes absence of evidence from evidence of present or absent disk source.
	kind: enum u8 {
		UNKNOWN;		// No decisive disk observation has been accepted.
		PRESENT;		// A disk observation supplies exact source backing.
		ABSENT;			// A disk observation confirms that the source is missing.
		UNAVAILABLE;	// The disk state carries a reason source could not be obtained.
	};
	source:			*Source_Backing;
	syntax_context:	[]u8;
	provenance:		Observation_Provenance;
	reason:			Unavailable_Reason;
}

// Tracks live overlay content and its relationship to the underlying source observation.
Overlay_State :: struct {
	installation_revision:	[]u8;
	source:					*Source_Backing;
	syntax_context:			[]u8;
	origin:					Overlay_Origin;
}

// Keeps disk and overlay evidence side by side so selecting an overlay does not erase disk history.
// A later event can expose a different branch, but selection still has to follow the document's binding and revision evidence rather than whichever bytes most recently arrived.
Document_State :: struct {
	document:			[]u8;
	provider_revision:	[]u8;
	binding:			Document_Binding;
	disk:				Disk_State;
	has_overlay:		bool;
	overlay:			Overlay_State;

	// Every provider revision accepted for this document; a token is never reassigned:
	used_revisions:		[..][]u8;
}

// Presents the effective source or unavailability reason without exposing mutable provider state.
Selected_Document :: struct {
	document:			[]u8;
	provider_revision:	[]u8;
	syntax_context:		[]u8;
	// Records which branch satisfied the capture independently of the source bytes.
	selection: enum u8 {
		OVERLAY;			// Select the active editor overlay.
		DISK;				// Select the last accepted disk state.
		RESTORED_OVERLAY;	// Select an overlay installed from recovery.
	};

	using payload: union kind: Selected_Document_Kind {
		.PRESENT,,		present: struct {
			source:				*Source_Backing;
			overlay_revision:	[]u8;
			provenance:			*Observation_Provenance;
		};

		.ABSENT,,		absent_provenance: *Observation_Provenance;

		.UNAVAILABLE,,	reason: Unavailable_Reason;
	};
}

// Represents the committed source-selection model for the session, not its parse results.
// Batch preparation works against this model and can fail before installation, which is why callers can retry without treating earlier events in a rejected batch as already accepted.
Provider_Model :: struct {
	descriptor:			Provider_Adapter_Descriptor;
	provider_namespace:	[]u8;
	session:			Session_ID;
	host_authority:		[]u8;
	limits:				Limits;
	documents:			[..]*Document_State;
	contexts:			[..]Admitted_Context;
	frontier_counter:	Identity_Counter;
	accepted_frontier:	[]u8;

	// Each accepted batch's copied identities and metadata; released with the model:
	batch_storage:		[..]*Pool;
}

// Controls how a provider treats a document that comes back after being unavailable.
Reappearance_Policy :: enum u8 {
	SAME_KEY;	// Keep the existing document identity when source reappears.
	FRESH_KEY;	// Assign a new document identity on reappearance.
}

// Advertises which consistency evidence a provider is able to supply.
Consistency_Capability :: enum_flags u8 {
	IMMUTABLE_CAPTURE;	// Can provide bytes that stay fixed for the capture lifetime.
	COHERENT_CAPTURE;	// Can attest a common capture token across observations.
}

// Classifies failures of provider operations separately from document-state outcomes.
Provider_Failure :: enum u8 {
	NONE;			// The provider descriptor was accepted.
	SCHEMA;			// The adapter schema is not supported.
	AUTHORITY;		// The required authority identity is absent or invalid.
	ALIAS_POLICY;	// The requested path alias policy is not supported.
	CONSISTENCY;	// The advertised capture consistency is not supported.
	LEASE;			// The advertised lease contract is not supported.
}

// Identifies which disk observation was supplied and which payload is meaningful.
Disk_Observation_Kind :: enum u8 {
	PRESENT;	// Supplies a source revision and its bytes.
	ABSENT;		// Supplies a provider revision attesting source absence.
}

// Selects the provider transition a host confirmation authorizes.
Confirmation_Action :: enum u8 {
	RESET;		// Authorise dropping the overlay in favour of observed disk state.
	RESTORE;	// Authorise installing the identified recovery candidate.
}

// Selects the document-event payload and state transition to validate.
Event_Kind :: enum u8 {
	SET_OVERLAY;		// Install complete replacement overlay content.
	EDIT_OVERLAY;		// Apply range edits against the specified overlay source revision.
	OBSERVE_DISK;		// Record a disk observation separately from the overlay.
	ACK_SAVE;			// Record the written revision and conditionally clear the saved overlay.
	RESET_OVERLAY;		// Drop the overlay using explicit host confirmation and disk evidence.
	RESTORE_OVERLAY;	// Install a confirmed recovery candidate as an overlay.
	RENAME;				// Select a rename transition, currently unsupported.
}

// Gives the caller stable reason codes for rejected provider operations.
Operation_Error_Code :: enum u8 {
	INVALID_VERSION;	// The request does not use a supported interface version.
	INVALID_ARGUMENT;	// An input violates the reported argument rule.
	INVALID_HANDLE;		// The registration is not valid for this operation.
	BASE_MISMATCH;		// The expected revision or frontier does not match current state.
	UNSUPPORTED_EVENT;	// The requested event transition is not implemented.
	ADMISSION_DENIED;	// Limits, capabilities or resources prevented admission.
	ACTIVE_SESSION;		// A conflicting session is already active.
	SERVICE_CLOSED;		// The service is no longer admitting the requested work.
}

// Identifies which argument constraint a rejected provider request violated.
Argument_Rule :: enum u8 {
	MISSING;				// A required input was not supplied.
	UNKNOWN_FIELD;			// The input names a field outside its schema.
	UNKNOWN_TAG;			// The input uses a tag outside its declared alternatives.
	DUPLICATE;				// A value that must be unique occurs more than once.
	WRONG_KIND;				// The input is not the expected variant or value kind.
	OUT_OF_RANGE;			// A value violates its permitted range.
	INVALID_ENCODING;		// The input bytes do not meet their encoding contract.
	INCONSISTENT_BINDING;	// The binding disagrees with the document or provider policy.
	INVALID_CONFIRMATION;	// Host confirmation does not authorise the requested transition.
}

// Identifies the state against which an expected base is checked.
Base_Scope :: enum u8 {
	FRONTIER;	// Compare against the accepted batch frontier.
	DOCUMENT;	// Compare against the tracked document's provider revision.
	SOURCE;		// Compare against the content revision of the relevant source.
	OVERLAY;	// Compare against the overlay installation revision.
}

// Preserves why selection could not supply source content for a document.
Unavailable_Reason :: enum u8 {
	NOT_CAPTURED;			// The requested document was not part of this capture.
	SOURCE_ABSENT;			// Affirmative evidence establishes that the source is missing.
	SOURCE_UNKNOWN;			// The source has no decisive presence or absence evidence.
	REVISION_UNAVAILABLE;	// The requested revision could not be provided.
	PROVIDER_UNAVAILABLE;	// Provider failure prevented obtaining a source observation.
}

// Distinguishes how an overlay originated so later transitions can interpret its baseline.
Overlay_Origin :: enum u8 {
	ACTIVE;		// Installed by an ordinary editor overlay update.
	RESTORED;	// Installed by accepting a recovery candidate.
}

// Identifies which source alternative was selected or whether none was available.
Selected_Document_Kind :: enum u8 {
	PRESENT;		// Selection supplies exact source backing.
	ABSENT;			// Selection supplies affirmative absence evidence.
	UNKNOWN;		// Selection has no decisive source observation.
	UNAVAILABLE;	// Selection has an explicit reason it cannot supply source.
}

// Only what this build implements: distinct host-issued keys and copied inline bytes.
// No alias validator or lease schema is registered:
validate_provider_descriptor :: (descriptor: Provider_Adapter_Descriptor) -> Provider_Failure {
	if descriptor.adapter_schema != SOURCE_PROVIDER_SCHEMA {
		return .SCHEMA;
	}


	if !descriptor.authority_identity.count {
		return .AUTHORITY;
	}


	if descriptor.case_alias_link_policy.kind != .DISTINCT_KEYS {
		return .ALIAS_POLICY;
	}


	if !descriptor.consistency_capabilities {
		return .CONSISTENCY;
	}


	return ifx descriptor.lease_capabilities.kind == .COPY_ONLY then .NONE else .LEASE;
}

// `K("document", [provider_namespace, document_policy_version:u32, provider_document_key])`:
document_id :: (provider_namespace: []u8, policy_version: u32, document_key: []u8) -> []u8 {
	encoded := epoch_bytes_le(policy_version);
	return make_key("document", provider_namespace, ([]u8).{data = encoded.data, count = 4}, document_key);
}

// `K("source", [u32 1, u64 byte_count, DIGEST128(bytes)])`:
source_revision_of :: (bytes: []u8) -> []u8 {
	digest := digest_128(bytes);
	version: [4]u8 = [1, 0, 0, 0];
	count := epoch_bytes_le(xx bytes.count);
	return make_key("source", version, count, digest.bytes);
}

provider_revision_id :: (provider_namespace: []u8, session: Session_ID, document: []u8, token: []u8) -> []u8 {
	return make_key("provider-revision", provider_namespace, xx session, document, token);
}

provider_frontier_id :: (provider_namespace: []u8, session: Session_ID, token: u64) -> []u8 {
	encoded := epoch_bytes_le(token);
	return make_key("provider-frontier", provider_namespace, xx session, encoded);
}

disk_present :: (
	syntax_context:		[]u8,
	provenance:			Observation_Provenance,
	source:				Source_Input,
	source_revision:	[]u8
) -> Disk_Observation {
	return {
		syntax_context = syntax_context,
		provenance = provenance,
		payload = {
			kind = .PRESENT,
			present = {
				source = source,
				source_revision = source_revision
			},
		},
	};
}

disk_absent :: (
	syntax_context:		[]u8,
	provenance:			Observation_Provenance,
	provider_revision:	[]u8
) -> Disk_Observation {
	return {
		syntax_context = syntax_context,
		provenance = provenance,
		payload = {
			kind = .ABSENT,
			provider_revision = provider_revision
		},
	};
}

retain_source :: (backing: *Source_Backing) {
	atomic_add(*backing.references, 1);
}

release_source :: (backing: *Source_Backing) {
	previous := atomic_add(*backing.references, -1);
	assert(previous > 0);
	if previous == 1 {
		quota := backing.quota;
		count := backing.bytes.count;
		oversized := backing.oversized;
		free(backing.revision.data);
		free(backing.bytes.data);
		free(backing);
		return_source_bytes(quota, count, oversized);
	}
}

return_source_bytes :: (quota: *Source_Byte_Quota, count: s64, oversized: bool) {
	if quota && count {
		lock(
			*quota.gate,
			#code {
				assert(quota.bytes >= count);
				quota.bytes -= count;
				if oversized {
					assert(quota.oversized);
					quota.oversized = false;
				}
			}
		);
	}
}

selected_source :: (selected: Selected_Document) -> *Source_Backing {
	return (ifx selected.kind == .PRESENT then selected.present.source);
}

selected_provenance :: (selected: Selected_Document) -> *Observation_Provenance {
	if selected.kind == {
		case .PRESENT;
			return selected.present.provenance;
		case .ABSENT;
			return selected.absent_provenance;
	}

	return null;
}

// An overlay takes precedence over the acknowledged disk branch:
// Otherwise a disk observation could replace unsaved bytes before the host removes the overlay.
selected_document :: (state: *Document_State) -> Selected_Document {
	result := Selected_Document.{document = state.document, provider_revision = state.provider_revision};
	if state.has_overlay {
		result.kind = .PRESENT;
		result.present = {source = state.overlay.source, overlay_revision = state.overlay.installation_revision};
		result.syntax_context = state.overlay.syntax_context;
		result.selection = ifx state.overlay.origin == .RESTORED
			then .RESTORED_OVERLAY
			else .OVERLAY;
		return result;
	}


	result.syntax_context = state.disk.syntax_context;
	result.selection = .DISK;
	if state.disk.kind == {
		case .PRESENT;
			result.kind = .PRESENT;
			result.present = {source = state.disk.source, provenance = *state.disk.provenance};

		case .ABSENT;
			result.kind = .ABSENT;
			result.absent_provenance = *state.disk.provenance;

		case .UNKNOWN;
			result.kind = .UNKNOWN;

		case .UNAVAILABLE;
			result.kind = .UNAVAILABLE;
			result.reason = state.disk.reason;
	}

	return result;
}

// The descriptor must already have passed `validate_provider_descriptor`.
// The initial frontier precedes every accepted batch:
open_provider_model :: (descriptor: Provider_Adapter_Descriptor, provider_namespace: []u8, session: Session_ID, host_authority: []u8, limits: Limits) -> *Provider_Model {
	model := try_open_provider_model(descriptor, provider_namespace, session, host_authority, limits);
	assert(!!model);
	return model;
}

try_open_provider_model :: (
	descriptor: Provider_Adapter_Descriptor,
	provider_namespace: []u8,
	session: Session_ID,
	host_authority: []u8,
	limits: Limits
) -> *Provider_Model {
	allocator := context.allocator;
	model_ok, storage := try_output_array(allocator, 1, Provider_Model);
	if !model_ok {
		return null;
	}


	model := storage.data;
	model.* = {};
	committed := false;
	defer {
		if !committed {
			free(model.descriptor.authority_identity.data);
			free(model.host_authority.data);
			free(model.session.([]u8).data);
			free(model.provider_namespace.data);
			free(model);
		}
	}

	namespace_ok, namespace_copy := try_output_bytes(allocator, provider_namespace);
	if !namespace_ok {
		return null;
	}


	model.provider_namespace = namespace_copy;
	session_ok, session_copy := try_output_bytes(allocator, session.([]u8));
	if !session_ok {
		return null;
	}


	model.session = xx session_copy;
	authority_ok, authority_copy := try_output_bytes(allocator, host_authority);
	if !authority_ok {
		return null;
	}


	model.host_authority = authority_copy;
	descriptor_ok, descriptor_authority := try_output_bytes(allocator, descriptor.authority_identity);
	if !descriptor_ok {
		return null;
	}


	model.descriptor = descriptor;
	model.descriptor.adapter_schema = SOURCE_PROVIDER_SCHEMA;
	model.descriptor.authority_identity = descriptor_authority;
	model.descriptor.lease_capabilities.lease_schema = "";
	frontier_ok, frontier, counter := try_source_batch_frontier(model, allocator);
	if !frontier_ok {
		return null;
	}


	model.limits = limits;
	model.frontier_counter = counter;
	model.accepted_frontier = frontier;
	committed = true;
	return model;
}

close_provider_model :: (model: *Provider_Model) {
	for model.documents {
		release_document_sources(it);
		array_free(it.used_revisions);
		free(it);
	}

	array_free(model.documents);
	array_free(model.contexts);
	for model.batch_storage {
		release(it);
		free(it);
	}

	array_free(model.batch_storage);
	free(model.descriptor.authority_identity.data);
	free(model);
}

find_document :: (model: *Provider_Model, document: []u8) -> *Document_State {
	for model.documents {
		if bytes_equal(it.document, document) {
			return it;
		}
	}


	return null;
}

// Tracked documents in canonical `DocumentID` order; the states stay owned by the model:
tracked_documents :: (model: *Provider_Model, scratch: Allocator = temp) -> (documents: []*Document_State, ok: bool) {
	ok, result := try_output_array(scratch, model.documents.count, *Document_State);
	if !ok || !result.count {
		return [], ok;
	}


	memcpy(result.data, model.documents.data, result.count * size_of(*Document_State));
	for i: 1..result.count - 1 {
		j := i;
		while j > 0 && compare_canonical(result[j - 1].document, result[j].document) > 0 {
			result[j - 1], result[j] = result[j], result[j - 1];
			j -= 1;
		}
	}

	return result, true;
}

has_context :: (model: *Provider_Model, identity: []u8) -> bool {
	return find_context(model, identity) != null;
}

find_context :: (model: *Provider_Model, identity: []u8) -> *Admitted_Context {
	for * model.contexts {
		if bytes_equal(it.identity, identity) {
			return it;
		}
	}


	return null;
}

// Session-level registrations from `OpenSession`; all are admitted or none:
register_contexts :: (model: *Provider_Model, registrations: []Context_Registration) -> bool, Operation_Error {
	if !registrations.count {
		return true, {};
	}


	allocator := context.allocator;
	exhausted := Operation_Error.{code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	staging_ok, admitted := try_output_array(allocator, registrations.count, Admitted_Context);
	if !staging_ok {
		return false, exhausted;
	}


	defer free(admitted.data);

	for registrations {
		failure, context_value := validate_context_registration(it.identity, it.descriptor);
		duplicate := has_context(model, context_value.identity);
		for previous: 0..it_index - 1 {
			duplicate ||= bytes_equal(admitted[previous].identity, context_value.identity);
		}

		if failure != .NONE || duplicate {
			rule := ifx failure != .NONE
				then Argument_Rule.INVALID_ENCODING
				else .DUPLICATE;

			return false, try_output_argument_error(allocator, rule, "contexts", it_index);
		}


		admitted[it_index] = context_value;
	}

	pool := try_source_batch_pool(allocator);
	if !pool {
		return false, exhausted;
	}


	defer {
		if pool {
			release(pool);
			free(pool);
		}
	}

	for * admitted {
		fields := (*[]u8).[
			*it.identity,
			*it.descriptor,
			*it.paths.visible_filename.code_units,
			*it.paths.visible_directory.code_units,
			*it.paths.relative_base.code_units,
		];
		for fields {
			ok, storage := try_source_batch_metadata(pool, it.*);
			if !ok {
				return false, exhausted;
			}


			it.* = storage;
		}
	}


	commit_ok, commit := try_source_batch_commit(model, 0, admitted.count, allocator);
	if !commit_ok {
		return false, exhausted;
	}


	if !try_source_batch_storage(model, allocator) {
		free(commit.contexts.data);
		return false, exhausted;
	}


	if commit.contexts.count {
		previous := model.contexts;
		model.contexts.data = commit.contexts.data;
		model.contexts.allocated = commit.contexts.count;
		model.contexts.allocator = allocator;
		array_free(previous);
	}

	for admitted {
		append_reserved_provider_entry(*model.contexts, it);
	}

	append_reserved_provider_entry(*model.batch_storage, pool);
	pool = null;

	return true, {};
}

// Validates the whole batch against staged copies, then commits every member and one new frontier together, or nothing:
// Readers use a frontier as one source-selection boundary; a partially applied batch would make that boundary describe a workspace the provider never accepted.
apply_source_batch :: (model: *Provider_Model, batch: Source_Batch) -> (ok: bool, frontier: []u8, error: Operation_Error) {
	storage := try_source_batch_pool();
	if !storage {
		return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	ok, frontier, error := apply_source_batch_with_storage(model, batch, storage);
	return ok, frontier, error;
}

#scope_module

apply_source_batch_with_storage :: (
	model:						*Provider_Model,
	batch:						Source_Batch,
	storage:					*Pool,
	storage_allocator:			Allocator = context.allocator,
	state_allocator:			Allocator = context.allocator,
	revision_allocator:			Allocator = context.allocator,
	source_allocator:			Allocator = context.allocator,
	source_bytes_allocator:		Allocator = context.allocator,
	source_identity_allocator:	Allocator = context.allocator,
	edit_allocator:				Allocator = context.allocator,
	state_list_allocator:		Allocator = context.allocator,
	reference_list_allocator:	Allocator = context.allocator,
	context_list_allocator:		Allocator = context.allocator,
	path_allocator:				Allocator = context.allocator,
	commit_allocator:			Allocator = context.allocator,
	frontier_allocator:			Allocator = context.allocator,
	metadata_allocator:			Allocator = {},
	source_quota:				*Source_Byte_Quota = null
) -> (ok: bool, frontier: []u8, error: Operation_Error) {
	staging := Batch_Staging.{
		model	= model,
		storage	= storage,
		state_allocator				= state_allocator,
		revision_allocator			= revision_allocator,
		source_allocator			= source_allocator,
		source_bytes_allocator		= source_bytes_allocator,
		source_identity_allocator	= source_identity_allocator,
		edit_allocator				= edit_allocator,
		state_list_allocator		= state_list_allocator,
		reference_list_allocator	= reference_list_allocator,
		context_list_allocator		= context_list_allocator,
		path_allocator				= path_allocator,
		metadata_allocator			= metadata_allocator,
		source_quota				= source_quota,
	};

	if !staging.metadata_allocator.proc {
		staging.metadata_allocator = {proc = source_batch_metadata_pool_allocate, data = storage};
	}

	set_allocators(staging.storage);
	paths_ok, paths := try_output_array(path_allocator, 4, Path_Step);
	if !paths_ok {
		discard_staging(*staging);
		return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	staging.path.data = paths.data;
	staging.path.allocated = paths.count;
	staging.path.allocator = path_allocator;

	// The staging storage is disposable until the whole batch and its revision claims validate.
	// Build the proposed document/context state without changing the model readers can see:
	ok := stage_batch(*staging, batch);
	if !ok {
		discard_staging(*staging);
		return false, [], staging.error;
	}


	new_documents: s64;
	for staging.states {
		if !find_document(model, it.document) {
			new_documents += 1;
		}
	}

	commit_ok, commit := try_source_batch_commit(model, new_documents, staging.contexts.count, commit_allocator);
	if !commit_ok {
		discard_staging(*staging);
		return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	defer {
		free(commit.documents.data,, commit_allocator);
		free(commit.contexts.data,, commit_allocator);
	}

	frontier_ok, frontier, counter := try_source_batch_frontier(model, frontier_allocator);
	if !frontier_ok {
		discard_staging(*staging);
		return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	defer free(frontier.data,, frontier_allocator);

	if !try_source_batch_storage(model, storage_allocator) {
		discard_staging(*staging);
		return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	// All fallible preparation has succeeded.
	// Install any replacement arrays before transferring staged records into them; existing document slots keep their allocations but take staged state:
	if commit.documents.count {
		previous := model.documents;
		model.documents.data = commit.documents.data;
		model.documents.allocated = commit.documents.count;
		model.documents.allocator = commit_allocator;
		commit.documents = [];
		array_free(previous);
	}

	if commit.contexts.count {
		previous := model.contexts;
		model.contexts.data = commit.contexts.data;
		model.contexts.allocated = commit.contexts.count;
		model.contexts.allocator = commit_allocator;
		commit.contexts = [];
		array_free(previous);
	}

	for staging.contexts {
		append_reserved_provider_entry(*model.contexts, it);
	}

	for staged: staging.states {
		existing := find_document(model, staged.document);
		if existing {
			release_document_sources(existing);
			array_free(existing.used_revisions);
			existing.* = staged.*;
			free(staged);
		} else {
			append_reserved_provider_entry(*model.documents, staged);
		}
	}

	// The accepted records can still refer to bytes in the staging pool, so it remains live after commit.
	// Publish the frontier only after every record is installed:
	model.frontier_counter = counter;
	model.accepted_frontier = frontier;
	frontier = [];
	append_reserved_provider_entry(*model.batch_storage, staging.storage);
	array_free(staging.states);
	array_free(staging.contexts);
	array_free(staging.referenced_contexts);
	array_free(staging.path);
	return true, model.accepted_frontier, {};
}

try_source_edit_size :: (current: s64, removed: s64, replacement: s64, capacity: s64) -> bool, s64 {
	if current < 0 || removed < 0 || removed > current || replacement < 0 || capacity < 0 {
		return false, 0;
	}


	retained := current - removed;
	if replacement > capacity || retained > capacity - replacement {
		return false, 0;
	}


	return true, retained + replacement;
}

#scope_file

// Holds provisional batch updates so admission can fail without changing the published provider model.
Batch_Staging :: struct {
	model:					*Provider_Model;
	states:					[..]*Document_State;
	contexts:				[..]Admitted_Context;
	referenced_contexts:	[..][]u8;
	error:					Operation_Error;
	path:					[..]Path_Step;
	storage:				*Pool;
	state_allocator:			Allocator;
	revision_allocator:			Allocator;
	source_allocator:			Allocator;
	source_bytes_allocator:		Allocator;
	source_identity_allocator:	Allocator;
	edit_allocator:				Allocator;
	state_list_allocator:		Allocator;
	reference_list_allocator:	Allocator;
	context_list_allocator:		Allocator;
	path_allocator:				Allocator;
	metadata_allocator:			Allocator;
	metadata_failed:		bool;
	source_quota:			*Source_Byte_Quota;
}

release_document_sources :: (state: *Document_State) {
	if state.disk.source {
		release_source(state.disk.source);
	}

	if state.has_overlay {
		release_source(state.overlay.source);
	}
}

discard_staging :: (staging: *Batch_Staging) {
	for staging.states {
		release_document_sources(it);
		array_free(it.used_revisions);
		free(it);
	}

	array_free(staging.states);
	array_free(staging.contexts);
	array_free(staging.referenced_contexts);
	array_free(staging.path);
	release(staging.storage);
	free(staging.storage);
}

own :: (staging: *Batch_Staging, bytes: []u8) -> []u8 {
	if staging.metadata_failed {
		return [];
	}


	ok, copied := try_output_bytes(staging.metadata_allocator, bytes);
	if !ok {
		staging.metadata_failed = true;
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}

	return copied;
}

reject :: (staging: *Batch_Staging, code: Operation_Error_Code) -> bool {
	ok, path := try_output_array(staging.path_allocator, staging.path.count, Path_Step);
	if !ok {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	if path.count {
		memcpy(path.data, staging.path.data, path.count * size_of(Path_Step));
	}

	staging.error.code = code;
	staging.error.path = path;
	return false;
}

append_staging_path :: (staging: *Batch_Staging, field: Path_Step, element: Path_Step) -> bool {
	if staging.path.allocated - staging.path.count < 2 {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	staging.path.data[staging.path.count] = field;
	staging.path.data[staging.path.count + 1] = element;
	staging.path.count += 2;
	return true;
}

append_staging_fields :: (staging: *Batch_Staging, names: []string) -> bool {
	if names.count > staging.path.allocated - staging.path.count {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	for names {
		staging.path.data[staging.path.count] = {kind = .FIELD, name = it};
		staging.path.count += 1;
	}

	return true;
}

argument :: (staging: *Batch_Staging, rule: Argument_Rule, names: .. string) -> bool {
	if !append_staging_fields(staging, names) {
		return false;
	}

	staging.error.rule = rule;
	return reject(staging, .INVALID_ARGUMENT);
}

base_mismatch :: (staging: *Batch_Staging, scope: Base_Scope, document: []u8) -> bool {
	staging.error.scope = scope;
	staging.error.document = document;
	return reject(staging, .BASE_MISMATCH);
}

limit :: (staging: *Batch_Staging, name: Limit_Name) -> bool {
	staging.error.admission = {kind = .LIMIT, limit = name};
	return reject(staging, .ADMISSION_DENIED);
}

capability :: (staging: *Batch_Staging, schema: string) -> bool {
	staging.error.admission = {kind = .CAPABILITY, schema = schema};
	return reject(staging, .ADMISSION_DENIED);
}

new_source :: (staging: *Batch_Staging, bytes: []u8) -> *Source_Backing {
	quota := staging.source_quota;
	count := bytes.count;
	oversized: bool;
	if quota && count {
		lock(
			*quota.gate,
			#code {
				// Every charged backing has a live or staging reference; the last release returns its charge.
				admission := budget_admission(quota.budget, quota.limit, quota.bytes, count, can_evict = false, allow_oversized = true, oversized_live = quota.oversized);
				if admission == .REJECTED {
					limit(staging, .RETAINED_SOURCE_BYTES);
					return null;
				}


				oversized = admission == .OVERSIZED;
				quota.oversized ||= oversized;
				quota.bytes += count;
			}
		);
	}

	transferred := false;
	defer {
		if !transferred {
			return_source_bytes(quota, count, oversized);
		}
	}

	ok, storage := try_output_array(staging.source_allocator, 1, Source_Backing);
	if !ok {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return null;
	}


	backing := storage.data;
	bytes_ok, copied := try_output_bytes(staging.source_bytes_allocator, bytes);
	if !bytes_ok {
		free(backing);
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return null;
	}


	version: [4]u8 = [1, 0, 0, 0];
	byte_count: [8]u8;
	for 0..7 {
		byte_count[it] = xx ((bytes.count >> (8 * it)) & 0xFF);
	}

	digest := digest_128(bytes);
	identity_ok, identity := try_output_key(staging.source_identity_allocator, "source", version, byte_count, digest.bytes);
	if !identity_ok {
		free(copied.data);
		free(backing);
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return null;
	}


	backing.bytes = copied;
	backing.revision = identity;
	backing.references = 1;
	backing.quota = quota;
	backing.oversized = oversized;
	transferred = true;
	return backing;
}

key_fields :: (key: []u8, tag: string, fields: [][]u8) -> bool {
	ok, view := parse_key_into(key, fields);
	return ok && view.tag.(string) == tag && view.fields.count == fields.count;
}

stage_batch :: (staging: *Batch_Staging, batch: Source_Batch) -> bool {
	model := staging.model;
	if batch.version != INTERFACE_VERSION {
		staging.error.code = .INVALID_VERSION;
		return false;
	}


	if !bytes_equal(xx batch.session, xx model.session) {
		return argument(staging, .INCONSISTENT_BINDING, "session");
	}


	if !batch.events.count {
		return argument(staging, .MISSING, "events");
	}


	if !within_limit(model.limits, .BATCH_EVENTS, batch.events.count) {
		return limit(staging, .BATCH_EVENTS);
	}


	if !bytes_equal(batch.expected_frontier, model.accepted_frontier) {
		return base_mismatch(staging, .FRONTIER, []);
	}


	contexts_ok, contexts := try_output_array(staging.context_list_allocator, batch.contexts.count, Admitted_Context);
	if !contexts_ok {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	staging.contexts.data = contexts.data;
	staging.contexts.allocated = contexts.count;
	staging.contexts.allocator = staging.context_list_allocator;
	for registration: batch.contexts {
		if !append_staging_path(
			staging,
			{kind = .FIELD, name = "contexts"},
			{kind = .ELEMENT, index = it_index}
		) {
			return false;
		}


		failure, admitted := validate_context_registration(registration.identity, registration.descriptor);
		if failure != .NONE {
			return argument(staging, .INVALID_ENCODING);
		}


		admitted.identity = own(staging, admitted.identity);
		admitted.descriptor = own(staging, admitted.descriptor);
		path_slots := (*Path_Value).[
			*admitted.paths.visible_filename,
			*admitted.paths.visible_directory,
			*admitted.paths.relative_base,
		];

		for path_slots {
			it.code_units = own(staging, it.code_units);
		}

		if staging.metadata_failed {
			return false;
		}


		duplicate := has_context(model, admitted.identity);
		for staging.contexts {
			duplicate ||= bytes_equal(it.identity, admitted.identity);
		}

		if duplicate {
			return argument(staging, .DUPLICATE);
		}


		if !append_staging_entry(staging, *staging.contexts, admitted) {
			return false;
		}


		staging.path.count = 0;
	}


	states_ok, states := try_output_array(staging.state_list_allocator, batch.events.count, *Document_State);
	if !states_ok {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	staging.states.data = states.data;
	staging.states.allocated = states.count;
	staging.states.allocator = staging.state_list_allocator;
	references_ok, references := try_source_batch_references(batch.events.count, staging.reference_list_allocator);
	if !references_ok {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	staging.referenced_contexts = references;
	tracked_count := model.documents.count;
	for event, event_index: batch.events {
		if !append_staging_path(
			staging,
			{kind = .FIELD, name = "events"},
			{kind = .ELEMENT, index = event_index}
		) {
			return false;
		}


		for 0..event_index - 1 {
			if bytes_equal(batch.events[it].document, event.document) {
				return argument(staging, .DUPLICATE, "document");
			}
		}


		existing := find_document(model, event.document);
		if !existing {
			tracked_count += 1;
			if !within_limit(model.limits, .CAPTURE_DOCUMENTS, tracked_count) {
				return limit(staging, .CAPTURE_DOCUMENTS);
			}
		}


		if !stage_event(staging, event, existing) {
			return false;
		}


		staging.path.count = 0;
	}


	// Each new registration must be used by this batch:
	for staging.contexts {
		used := false;
		for referenced: staging.referenced_contexts {
			used ||= bytes_equal(referenced, it.identity);
		}

		if !used {
			if !append_staging_path(
				staging,
				{kind = .FIELD, name = "contexts"},
				{kind = .ELEMENT, index = it_index}
			) {
				return false;
			}


			return argument(staging, .INCONSISTENT_BINDING);
		}
	}


	return true;
}

append_reserved_provider_entry :: (list: *[..]$T, entry: T) {
	assert(list.count < list.allocated);
	(list.data + list.count).* = entry;
	list.count += 1;
}

append_staging_entry :: (staging: *Batch_Staging, list: *[..]$T, entry: T) -> bool {
	if list.count >= list.allocated {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	append_reserved_provider_entry(list, entry);
	return true;
}

require_staging_context :: (staging: *Batch_Staging, identity: []u8, names: ..string) -> bool {
	if !append_staging_entry(staging, *staging.referenced_contexts, identity) {
		return false;
	}


	if has_context(staging.model, identity) {
		return true;
	}


	for staging.contexts {
		if bytes_equal(it.identity, identity) {
			return true;
		}
	}


	return argument(staging, .INCONSISTENT_BINDING, ..names);
}

// A host-issued key under this provider's namespace and policy version:
valid_document_key :: (model: *Provider_Model, document: []u8) -> bool {
	fields: [3][]u8;
	if !key_fields(document, "document", fields) || !bytes_equal(fields[0], model.provider_namespace) || !fields[2].count {
		return false;
	}


	encoded := epoch_bytes_le(model.descriptor.document_policy_version);
	return bytes_equal(fields[1], ([]u8).{data = encoded.data, count = 4});
}

bindings_equal :: (a: Document_Binding, b: Document_Binding) -> bool {
	return bytes_equal(a.document, b.document)
		&& a.absolute_path.encoding == b.absolute_path.encoding
		&& bytes_equal(a.absolute_path.code_units, b.absolute_path.code_units)
		&& a.provider_policy_version == b.provider_policy_version;
}

expected_equal :: (a: Expected_Provider_State, b: Expected_Provider_State) -> bool {
	return a.kind == b.kind && (a.kind == .UNTRACKED || bytes_equal(a.revision, b.revision));
}

stage_source :: (staging: *Batch_Staging, input: Source_Input, names: .. string) -> *Source_Backing {
	if input.kind != .INLINE_BYTES {
		if !append_staging_fields(staging, names) {
			return null;
		}


		capability(staging, "PROVIDER_LEASE");
		return null;
	}


	if !within_limit(staging.model.limits, .SOURCE_BYTES, input.bytes.count) {
		limit(staging, .SOURCE_BYTES);
		return null;
	}


	return new_source(staging, input.bytes);
}

valid_provenance :: (staging: *Batch_Staging, provenance: Observation_Provenance) -> bool {
	if !provenance.provider_identity.count || !provenance.observation_token.count {
		return argument(staging, .MISSING, "observation_provenance");
	}


	if provenance.consistency.kind == .COHERENT_CAPTURE {
		if !(staging.model.descriptor.consistency_capabilities & .COHERENT_CAPTURE) {
			return capability(staging, "COHERENT_CAPTURE");
		}


		if !provenance.consistency.capture_token.count || !bytes_equal(provenance.consistency.provider_namespace, staging.model.provider_namespace) {
			return argument(staging, .INCONSISTENT_BINDING, "observation_provenance", "consistency");
		}
	}


	return true;
}

// Applies a disk observation to `state.disk`, checking its revision claim against the bytes rather than trusting it:
stage_disk :: (staging: *Batch_Staging, state: *Document_State, observation: Disk_Observation, resulting: []u8) -> bool {
	if !require_staging_context(staging, observation.syntax_context, "disk", "context") {
		return false;
	}


	if !valid_provenance(staging, observation.provenance) {
		return false;
	}


	if observation.kind == .ABSENT {
		if !bytes_equal(observation.provider_revision, resulting) {
			return argument(staging, .INCONSISTENT_BINDING, "disk", "provider_revision");
		}


		syntax_context := own(staging, observation.syntax_context);
		provenance := owned_provenance(staging, observation.provenance);
		if staging.metadata_failed {
			return false;
		}


		if state.disk.source {
			release_source(state.disk.source);
		}

		state.disk = {
			kind = .ABSENT,
			syntax_context = syntax_context,
			provenance = provenance,
		};
		return true;
	}


	source := stage_source(staging, observation.present.source, "disk", "source");
	if !source {
		return false;
	}


	if !bytes_equal(source.revision, observation.present.source_revision) {
		release_source(source);
		return argument(staging, .INCONSISTENT_BINDING, "disk", "source_revision");
	}


	syntax_context := own(staging, observation.syntax_context);
	provenance := owned_provenance(staging, observation.provenance);
	if staging.metadata_failed {
		release_source(source);
		return false;
	}


	if state.disk.source {
		release_source(state.disk.source);
	}

	state.disk = {
		kind = .PRESENT,
		source = source,
		syntax_context = syntax_context,
		provenance = provenance,
	};
	return true;
}

owned_provenance :: (staging: *Batch_Staging, provenance: Observation_Provenance) -> Observation_Provenance {
	result := provenance;
	result.provider_identity = own(staging, provenance.provider_identity);
	result.observation_token = own(staging, provenance.observation_token);
	result.consistency.provider_namespace = own(staging, provenance.consistency.provider_namespace);
	result.consistency.capture_token = own(staging, provenance.consistency.capture_token);
	return result;
}

valid_confirmation :: (staging: *Batch_Staging, event: Document_Event, confirmation: Host_Confirmation, action: Confirmation_Action) -> bool {
	return confirmation.action == action
		&& confirmation.confirmation_token.count
		&& bytes_equal(confirmation.host_authority, staging.model.host_authority)
		&& bytes_equal(confirmation.document, event.document)
		&& expected_equal(confirmation.expected_provider_state, event.expected_provider_state);
}

clear_overlay :: (state: *Document_State) {
	if state.has_overlay {
		release_source(state.overlay.source);
		state.has_overlay = false;
		state.overlay = {};
	}
}

install_overlay :: (staging: *Batch_Staging, state: *Document_State, source: *Source_Backing, event: Document_Event, origin: Overlay_Origin) -> bool {
	revision := own(staging, event.resulting_provider_revision);
	syntax_context := own(staging, event.source_context);
	if staging.metadata_failed {
		release_source(source);
		return false;
	}


	clear_overlay(state);
	state.has_overlay = true;
	state.overlay = {
		installation_revision = revision,
		source = source,
		syntax_context = syntax_context,
		origin = origin,
	};

	return true;
}

stage_edited_source :: (staging: *Batch_Staging, source: *Source_Backing, edits: [] Range_Edit) -> *Source_Backing {
	current := source.bytes;
	owned: [] u8;
	defer free(owned.data);

	for edit: edits {
		if edit.start_byte > edit.end_byte || edit.end_byte > xx current.count {
			if !append_staging_path(
				staging,
				{kind = .FIELD, name = "edits"},
				{kind = .ELEMENT, index = it_index}
			) {
				return null;
			}


			argument(staging, .OUT_OF_RANGE);
			return null;
		}


		removed := (edit.end_byte - edit.start_byte).(s64);
		ok, size := try_source_edit_size(current.count, removed, edit.replacement.count, staging.model.limits.values[Limit_Name.SOURCE_BYTES]);
		if !ok {
			limit(staging, .SOURCE_BYTES);
			return null;
		}


		ok=, next := try_output_array(staging.edit_allocator, size, u8);
		if !ok {
			staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			return null;
		}


		start := edit.start_byte.(s64);
		if start {
			memcpy(next.data, current.data, start);
		}

		if edit.replacement.count {
			memcpy(next.data + start, edit.replacement.data, edit.replacement.count);
		}

		tail := current.count - edit.end_byte.(s64);
		if tail {
			memcpy(next.data + start + edit.replacement.count, current.data + edit.end_byte.(s64), tail);
		}

		free(owned.data);
		owned = next;
		current = next;
	}

	return new_source(staging, current);
}

stage_event :: (staging: *Batch_Staging, event: Document_Event, existing: *Document_State) -> bool {
	model := staging.model;
	if event.kind == .RENAME {
		staging.error.event_tag = "RENAME";
		return reject(staging, .UNSUPPORTED_EVENT);
	}


	if !valid_document_key(model, event.document) {
		return argument(staging, .INCONSISTENT_BINDING, "document");
	}


	// The expected state is checked against the authoritative tracked state before anything is acquired:
	if event.expected_provider_state.kind == .UNTRACKED {
		if existing {
			return base_mismatch(staging, .DOCUMENT, event.document);
		}


		if event.kind != .SET_OVERLAY && event.kind != .OBSERVE_DISK && event.kind != .RESTORE_OVERLAY {
			return base_mismatch(staging, .DOCUMENT, event.document);
		}
	} else if !existing || !bytes_equal(existing.provider_revision, event.expected_provider_state.revision) {
		return base_mismatch(staging, .DOCUMENT, event.document);
	}


	if existing {
		if event.binding && !bindings_equal(event.binding.*, existing.binding) {
			return argument(staging, .INCONSISTENT_BINDING, "binding");
		}
	} else {
		if !event.binding {
			return argument(staging, .MISSING, "binding");
		}


		binding := event.binding.*;
		platform_ok := binding.absolute_path.encoding == model.descriptor.path_platform;
		if (!bytes_equal(binding.document, event.document) || binding.provider_policy_version != model.descriptor.document_policy_version
			|| !platform_ok || !path_is_valid(binding.absolute_path)
		) {
			return argument(staging, .INCONSISTENT_BINDING, "binding");
		}


		if !within_limit(model.limits, .PATH_BYTES, binding.absolute_path.code_units.count) {
			return limit(staging, .PATH_BYTES);
		}
	}


	revision_fields: [4][]u8;
	revision_ok := key_fields(event.resulting_provider_revision, "provider-revision", revision_fields);
	if (!revision_ok || !bytes_equal(revision_fields[0], model.provider_namespace) || !bytes_equal(revision_fields[1], xx model.session)
		|| !bytes_equal(revision_fields[2], event.document) || !revision_fields[3].count
	) {
		return argument(staging, .INCONSISTENT_BINDING, "resulting_provider_revision");
	}


	if existing {
		for existing.used_revisions {
			if bytes_equal(it, event.resulting_provider_revision) {
				return argument(staging, .DUPLICATE, "resulting_provider_revision");
			}
		}
	}


	if !require_staging_context(staging, event.source_context, "source_context") {
		return false;
	}


	// Stage a private copy of the tracked state; the model is untouched until commit:
	state_ok, state_storage := try_output_array(staging.state_allocator, 1, Document_State);
	if !state_ok {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	state := state_storage.data;
	state.* = {};
	if !append_staging_entry(staging, *staging.states, state) {
		free(state,, staging.state_allocator);
		return false;
	}


	revisions_ok, used_revisions := try_source_batch_revisions(existing, staging.revision_allocator);
	if !revisions_ok {
		staging.error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		return false;
	}


	if existing {
		state.* = existing.*;
		state.used_revisions = used_revisions;
		if state.disk.source {
			retain_source(state.disk.source);
		}

		if state.has_overlay {
			retain_source(state.overlay.source);
		}
	} else {
		state.used_revisions = used_revisions;
		state.document = own(staging, event.document);
		state.binding = event.binding.*;
		state.binding.document = state.document;
		state.binding.absolute_path.code_units = own(staging, event.binding.absolute_path.code_units);
		if staging.metadata_failed {
			return false;
		}

	}

	if event.kind == {
		case .SET_OVERLAY;
			source := stage_source(staging, event.source, "source");
			if !source {
				return false;
			}


			if !install_overlay(staging, state, source, event, .ACTIVE) {
				return false;
			}

		case .EDIT_OVERLAY;
			if !state.has_overlay {
				return base_mismatch(staging, .OVERLAY, event.document);
			}


			if !bytes_equal(event.edit_overlay.base_source_revision, state.overlay.source.revision) {
				return base_mismatch(staging, .SOURCE, event.document);
			}


			if !event.edit_overlay.edits.count {
				return argument(staging, .MISSING, "edits");
			}


			if !within_limit(model.limits, .EDITS_PER_EVENT, event.edit_overlay.edits.count) {
				return limit(staging, .EDITS_PER_EVENT);
			}


			origin := state.overlay.origin;
			source := stage_edited_source(staging, state.overlay.source, event.edit_overlay.edits);
			if !source {
				return false;
			}


			if !install_overlay(staging, state, source, event, origin) {
				return false;
			}

		case .OBSERVE_DISK;
			if !stage_disk(staging, state, event.disk, event.resulting_provider_revision) {
				return false;
			}

		case .ACK_SAVE;
			saved := event.ack_save;
			if saved.disk.kind != .PRESENT {
				return argument(staging, .WRONG_KIND, "disk");
			}


			if !stage_disk(staging, state, saved.disk, event.resulting_provider_revision) {
				return false;
			}


			if !bytes_equal(saved.written_source_revision, state.disk.source.revision) {
				return argument(staging, .INCONSISTENT_BINDING, "written_source_revision");
			}


			// Only the overlay installation the host saved is cleared, and only if its bytes are what was written:
			if state.has_overlay && bytes_equal(state.overlay.installation_revision, saved.expected_overlay_revision) {
				if !bytes_equal(state.overlay.source.revision, saved.written_source_revision) {
					return argument(staging, .INCONSISTENT_BINDING, "expected_overlay_revision");
				}


				clear_overlay(state);
			}

		case .RESET_OVERLAY;
			confirmation := event.reset_overlay.host_confirmation;
			if !valid_confirmation(staging, event, confirmation, .RESET) || confirmation.source_revision.count || confirmation.recovery_candidate.count {
				return argument(staging, .INVALID_CONFIRMATION, "host_confirmation");
			}


			if !stage_disk(staging, state, event.reset_overlay.disk, event.resulting_provider_revision) {
				return false;
			}


			clear_overlay(state);

		case .RESTORE_OVERLAY;
			restored := event.restore_overlay;
			source := stage_source(staging, restored.source, "source");
			if !source {
				return false;
			}


			confirmation := restored.host_confirmation;
			if (!valid_confirmation(staging, event, confirmation, .RESTORE) || !bytes_equal(confirmation.source_revision, source.revision)
				|| !restored.recovery_candidate.count || !bytes_equal(confirmation.recovery_candidate, restored.recovery_candidate)
			) {
				release_source(source);
				return argument(staging, .INVALID_CONFIRMATION, "host_confirmation");
			}


			if !install_overlay(staging, state, source, event, .RESTORED) {
				return false;
			}
	}


	// The event's context names the resulting selection; an older acknowledged disk context may differ under a newer overlay:
	selected := selected_document(state);
	if (selected.kind != .PRESENT && selected.kind != .ABSENT) || !bytes_equal(selected.syntax_context, event.source_context) {
		return argument(staging, .INCONSISTENT_BINDING, "source_context");
	}


	state.provider_revision = own(staging, event.resulting_provider_revision);
	if staging.metadata_failed {
		return false;
	}


	return append_staging_entry(staging, *state.used_revisions, state.provider_revision);
}
