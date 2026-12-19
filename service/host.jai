/*
The harness host exercises the service from the same side of the boundary as an editor integration.
It supplies project and disk evidence that the coordinator cannot manufacture, without making any test depend on a particular editor.

It translates disk observations and overlay events into revisioned submissions and dispatches completions serially.
The service still owns admission and work; the host never writes the source it observes.
*/

// Harness host (phase 4 step 3): the host side of `jai-cache-interface/1` for tests, the acceptance runner and measurements.
// It declares one project root, binds the service incarnation to an epoch reserved in that root, keys documents by their root-relative paths,
//  issues provider revisions, observation tokens and host confirmations, reads disk for observations
//  and drains completions through a serial dispatcher.  It never writes source files; only the issuer writes `.jaiParserEpoch`.

HARNESS_AUTHORITY_PREFIX	:: "jai-parser-harness:";
HARNESS_POLICY_VERSION		:: 1;

// Holds the host-side state used to drive a service session through the harness interface.
Harness_Host :: struct {
	service:			*Service;
	session:			Handle(.SESSION);
	session_identity:	Session_ID;

	// Absolute, `/`-separated, without a trailing separator:
	root:				string;

	epoch:				u64;
	workspace:			[]u8;
	provider_namespace:	[]u8;
	host_authority:		[]u8;
	revisions:			Identity_Counter;
	observations:		Identity_Counter;
	confirmations:		Identity_Counter;

	// Context identities the session already owns:
	registered:			[..][]u8;

	dispatching:		bool;
	dispatch_failures:	s64;
}

// Collects host changes into one submission so the service sees a consistent batch.
Host_Batch :: struct {
	open_error:		Operation_Error;
	open_failed:	bool;
	host:			*Harness_Host;
	description:	Session_Description;
	events:			[..]Document_Event;
	contexts:		[..]Context_Registration;
}

// Classifies why a harness host operation could not be completed.
Host_Failure :: enum u8 {
	NONE;				// The host opened successfully.
	INVALID_ROOT;		// The supplied project root cannot be used.
	EPOCH_UNAVAILABLE;	// The host could not establish epoch issuer state.
	SESSION_REJECTED;	// The service rejected the host's session request.
}

Completion_Handler :: #type (host: *Harness_Host, record: Completion_Record) -> bool;

open_harness_host :: (
	root: string,
	ceilings: Limits,
	minima: Limits,
	requested_limits := Limit_Request.{},
	persistence := OS == .WINDOWS,
	store_placement_confirmed := false
) -> Host_Failure, *Harness_Host, Operation_Error {
	allocator := context.allocator;
	exhausted := Operation_Error.{code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	root_ok, root_bytes := try_output_bytes(allocator, xx root);
	if !root_ok {
		return .SESSION_REJECTED, null, exhausted;
	}


	normalised: string = xx root_bytes;
	workspace, provider_namespace, host_authority: []u8;
	committed := false;
	defer {
		if !committed {
			free(host_authority.data);
			free(provider_namespace.data);
			free(workspace.data);
			free(root_bytes.data);
		}
	}

	for 0..normalised.count - 1 {
		if normalised[it] == "\\" {
			normalised[it] = "/";
		}
	}

	while normalised.count > 1 && normalised[normalised.count - 1] == "/" {
		normalised.count -= 1;
	}

	if !normalised.count || find_index_from_left(normalised, 0) >= 0 {
		return .INVALID_ROOT, null, {};
	}


	root_status := host_root_status(normalised);
	if root_status == .EXHAUSTED {
		return .SESSION_REJECTED, null, exhausted;
	}


	if root_status == .INVALID {
		return .INVALID_ROOT, null, {};
	}


	authority_ok, authority_text := try_host_join(allocator, HARNESS_AUTHORITY_PREFIX, "", normalised);
	if !authority_ok {
		return .SESSION_REJECTED, null, exhausted;
	}


	defer free(authority_text.data,, allocator);

	authority := authority_text.([]u8);
	workspace_ok: bool;
	workspace_ok, workspace = try_output_key(allocator, "workspace", xx HARNESS_AUTHORITY_PREFIX, xx normalised);
	if !workspace_ok {
		return .SESSION_REJECTED, null, exhausted;
	}


	provider_ok: bool;
	provider_ok, provider_namespace = try_output_key(allocator, "harness-provider", authority);
	if !provider_ok {
		return .SESSION_REJECTED, null, exhausted;
	}


	epoch_ok, epoch, epoch_failure := reserve_epoch(normalised, authority);
	if !epoch_ok {
		if epoch_failure == .RESOURCE_EXHAUSTED {
			return .SESSION_REJECTED, null, exhausted;
		}


		return .EPOCH_UNAVAILABLE, null, {};
	}


	epoch_bytes := epoch_bytes_le(epoch);
	host_authority_ok: bool;
	host_authority_ok, host_authority = try_output_key(allocator, "harness-host", authority, epoch_bytes);
	if !host_authority_ok {
		return .SESSION_REJECTED, null, exhausted;
	}


	selector := disabled_store_policy();
	registry: Store_Policy_Registry;
	project: Path_Value;
	store_namespace: []u8;
	defer free(project.code_units.data,, allocator);
	defer free(store_namespace.data,, allocator);

	configuration: Store_Policy_Registration;
	writer := Harness_Writer_Epoch.{normalised, authority, epoch};
	if persistence {
		#if OS == .WINDOWS {
			path_ok: bool;
			path_ok, project = try_host_path_value(normalised);
			namespace_ok: bool;
			namespace_ok, store_namespace = try_output_key(allocator, "harness-store", authority);
			if !path_ok || !namespace_ok {
				return .SESSION_REJECTED, null, exhausted;
			}


			configuration = {
				policy = {
					store_namespace = store_namespace,
					workspace = workspace,
					provider_namespace = provider_namespace,
				},
				project_root = project,
				authorise_initialisation = store_placement_confirmed,
				reserve_writer_epoch = reserve_harness_writer_epoch,
				epoch_data = *writer,
			};
			selector = {STORE_POLICY_SCHEMA, xx "harness"};
			registry = {resolve_harness_store, *configuration};
		} else {
			return .SESSION_REJECTED, null, capability(STORE_LOCAL_BINDING);
		}
	}


	host_ok, hosts := try_output_array(allocator, 1, Harness_Host);
	if !host_ok {
		return .SESSION_REJECTED, null, exhausted;
	}


	host := hosts.data;
	host.* = {};
	host.root = normalised;
	host.epoch = epoch;
	host.service = try_open_service(authority, epoch_bytes, ceilings, minima, registry);
	if !host.service {
		free(host);
		return .SESSION_REJECTED, null, exhausted;
	}


	host.workspace = workspace;
	host.provider_namespace = provider_namespace;
	host.host_authority = host_authority;
	options := Session_Options.{
		store_policy = selector,
		version = INTERFACE_VERSION,
		workspace = host.workspace,
		provider_namespace = host.provider_namespace,
		host_authority = host.host_authority,
		provider_capabilities = {
			adapter_schema = SOURCE_PROVIDER_SCHEMA,
			authority_identity = host.host_authority,
			document_policy_version = HARNESS_POLICY_VERSION,
			path_platform = ifx OS == .WINDOWS
				then .WINDOWS_UTF16LE
				else .POSIX_BYTES,
			consistency_capabilities = .IMMUTABLE_CAPTURE,
		},
		supported_tuples = [IMPLEMENTED_SCHEMA_TUPLE],
		requested_limits = requested_limits,
	};

	opened_ok, opened, error := open_session(host.service, options);
	host.service.store_policies = {};
	if !opened_ok {
		destroy(*host.service.directory);
		free(host.service.clock_identity.data);
		free(host.service.incarnation.namespace.data);
		free(host.service);
		free(host);
		return .SESSION_REJECTED, null, error;
	}


	host.session = opened.session;
	host.session_identity = opened.description.session_identity;
	committed = true;
	return .NONE, host, {};
}

// Shuts the session down, waits for `.STOPPED` and releases the session; child handles the caller still owns stay valid:
close_harness_host :: (host: *Harness_Host) -> bool, Operation_Error {
	ok, shutdown, error := request_shutdown(host.service, host.session);
	if !ok {
		return false, error;
	}


	waited_ok, waited, wait_error := wait(host.service, shutdown, {clock_identity = host.service.clock_identity, nanoseconds = U64_MAX});
	release(host.service, shutdown);
	if !waited_ok || waited.timed_out {
		return false, wait_error;
	}


	released, release_error := release(host.service, host.session);
	return released, release_error;
}

harness_document :: (host: *Harness_Host, relative: string) -> []u8 {
	return document_id(host.provider_namespace, HARNESS_POLICY_VERSION, xx relative);
}

// Relative paths stay inside the root: no absolute, drive or backslash spellings and no empty, `.` or `..` segments:
valid_relative :: (relative: string) -> bool {
	if (
		!relative.count
		|| relative[0] == "/"
		|| find_index_from_left(relative, 0) >= 0
		|| find_index_from_left(relative, #char "\\") >= 0
		|| find_index_from_left(relative, #char ":") >= 0
	) {
		return false;
	}


	start := 0;
	for 0..relative.count {
		if it < relative.count && relative[it] != "/" {
			continue;
		}


		segment := slice(relative, start, it - start);
		if !segment.count || segment == "." || segment == ".." {
			return false;
		}


		#if OS == .WINDOWS {
			last := segment[segment.count - 1];
			if last == #char "." || last == #char " " || (start == 0 && equal_nocase(segment, STORE_ROOT_NAME)) {
				return false;
			}
		}


		start = it + 1;
	}


	return true;
}

// Snapshots the accepted frontier and tracked states the batch's expected bases come from:
begin_batch :: (host: *Harness_Host) -> Host_Batch {
	ok, description, error := describe_session(host.service, host.session);
	if !ok {
		return {host = host, open_error = error, open_failed = true};
	}


	return {host = host, description = description};
}

set_overlay :: (batch: *Host_Batch, relative: string, text: string) -> bool {
	event := prepare(batch, relative);
	if !event {
		return false;
	}


	event.kind = .SET_OVERLAY;
	event.source = {kind = .INLINE_BYTES, bytes = xx text};
	return true;
}

// Edits apply to the tracked overlay's bytes, each to the previous edit's result:
edit_overlay :: (batch: *Host_Batch, relative: string, edits: []Range_Edit) -> bool {
	tracked := find_tracked(batch, relative);
	if !tracked || !tracked.has_overlay {
		return false;
	}


	event := prepare(batch, relative);
	if !event {
		return false;
	}


	event.kind = .EDIT_OVERLAY;
	event.edit_overlay = {base_source_revision = tracked.overlay_source_revision, edits = edits};
	return true;
}

// Present bytes, confirmed absence, or `false` when the file exists but cannot be read; a read failure is never absence:
observe_disk :: (batch: *Host_Batch, relative: string) -> bool {
	context_count := batch.contexts.count;
	event := prepare(batch, relative);
	if !event {
		return false;
	}


	ok, disk := disk_observation(batch.host, event, relative);
	if !ok {
		rollback_host_event(batch, context_count);
		return false;
	}


	event.kind = .OBSERVE_DISK;
	event.disk = disk;
	return true;
}

// The host saved an overlay installation's bytes itself (default: the current one); clearing it needs matching bytes:
ack_save :: (batch: *Host_Batch, relative: string, installation: []u8 = []) -> bool {
	tracked := find_tracked(batch, relative);
	if !tracked || !tracked.has_overlay {
		return false;
	}


	context_count := batch.contexts.count;
	event := prepare(batch, relative);
	if !event {
		return false;
	}


	ok, disk := disk_observation(batch.host, event, relative);
		if !ok || disk.kind != .PRESENT {
		free(disk.provenance.observation_token.data);
		rollback_host_event(batch, context_count);
		return false;
	}


	event.kind = .ACK_SAVE;
	expected_overlay_revision := ifx installation.count
		then installation
		else tracked.overlay_installation_revision;

	event.ack_save = {
		disk = disk,
		written_source_revision = disk.present.source_revision,
		expected_overlay_revision = expected_overlay_revision,
	};
	return true;
}

reset_overlay :: (batch: *Host_Batch, relative: string) -> bool {
	context_count := batch.contexts.count;
	event := prepare(batch, relative);
	if !event {
		return false;
	}


	if event.expected_provider_state.kind == .UNTRACKED {
		rollback_host_event(batch, context_count);
		return false;
	}


	confirmed, host_confirmation := confirmation(batch.host, event, .RESET);
	observed: bool;
	disk: Disk_Observation;
	if confirmed {
		observed, disk = disk_observation(batch.host, event, relative);
	}

	if !observed {
		free(host_confirmation.confirmation_token.data);
		rollback_host_event(batch, context_count);
		return false;
	}


	event.kind = .RESET_OVERLAY;
	event.reset_overlay = {disk = disk, host_confirmation = host_confirmation};
	return true;
}

// The host confirms restoring `text` from `candidate`; the confirmation binds both:
restore_overlay :: (batch: *Host_Batch, relative: string, text: string, candidate: []u8) -> bool {
	if !candidate.count {
		return false;
	}


	context_count := batch.contexts.count;
	event := prepare(batch, relative);
	if !event {
		return false;
	}


	ok, host_confirmation := confirmation(batch.host, event, .RESTORE);
	if !ok {
		rollback_host_event(batch, context_count);
		return false;
	}


	revision_ok, revision := try_host_source_revision(xx text);
	if !revision_ok {
		free(host_confirmation.confirmation_token.data);
		rollback_host_event(batch, context_count);
		return false;
	}


	host_confirmation.source_revision = revision;
	host_confirmation.recovery_candidate = candidate;
	event.kind = .RESTORE_OVERLAY;
	event.restore_overlay = {
		source = {kind = .INLINE_BYTES, bytes = xx text},
		host_confirmation = host_confirmation,
		recovery_candidate = candidate,
	};
	return true;
}

submit_batch :: (batch: *Host_Batch) -> bool, Accepted, Operation_Error {
	if batch.open_failed {
		return false, {}, batch.open_error;
	}


	host := batch.host;
	exhausted := Operation_Error.{code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	ready, registered := try_stage_host_append(host.registered, batch.contexts.count);
	if !ready {
		return false, {}, exhausted;
	}


	allocator := context.allocator;
	previous_count := registered.count;
	committed := false;
	defer {
		if !committed {
			for previous_count..registered.count - 1 {
				free(registered[it].data,, allocator);
			}
			if registered.data != host.registered.data {
				array_free(registered);
			}
		}
	}

	for batch.contexts {
		copied, identity := try_output_bytes(allocator, it.identity);
		if !copied {
			return false, {}, exhausted;
		}


		array_add(*registered, identity);
	}


	source_batch := Source_Batch.{
		version = INTERFACE_VERSION,
		session = host.session_identity,
		expected_frontier = batch.description.accepted_frontier,
		contexts = batch.contexts,
		events = batch.events,
	};
	ok, accepted, error := submit_source_batch(host.service, host.session, source_batch);
	if ok {
		commit_host_append(*host.registered, registered);
		host.registered.count = registered.count;
		committed = true;
	}

	return ok, accepted, error;
}

// Serial host dispatch: a nested call returns at once, and the outer loop keeps draining until nothing is ready.
// A handler's failure is counted, not retried; the delivered record stays observable through its registration.
dispatch_completions :: (host: *Harness_Host, handler: Completion_Handler, batch_size: u64 = 16) -> s64 {
	if host.dispatching {
		return 0;
	}


	host.dispatching = true;
	defer host.dispatching = false;

	count := 0;
	while true {
		ok, records := drain_completions(host.service, host.session, batch_size);
		if !ok || !records.count {
			break;
		}


		for * records {
			count += 1;
			if !handler(host, it.*) {
				host.dispatch_failures += 1;
			}

			free_observation(*it.observation);
		}

		array_free(records);
	}

	return count;
}

#scope_file

try_host_path_value :: (spelling: string) -> (ok: bool, value: Path_Value) {
	#if OS == .WINDOWS {
		ok, value := windows_path_value(spelling);
		return ok, value;
	} else {
		ok, value := posix_path_value(spelling);
		return ok, value;
	}
}

#scope_module

#if TEST_HOOKS && OS == .WINDOWS {
	// Distinguishes validation of the host root from opening a source file in test observations.
	Host_File_Attempt :: enum {
		ROOT_ATTRIBUTES;	// Probe the project root's native attributes.
		SOURCE_OPEN;		// Open an admitted editor source path for reading.
	}
	test_host_file_attempt: (operation: Host_File_Attempt, path: string);
}

try_host_join :: (allocator: Allocator, prefix: string, separator: string, suffix: string) -> (ok: bool, text: string) {
	if separator.count > S64_MAX - prefix.count || suffix.count > S64_MAX - prefix.count - separator.count {
		return false, "";
	}


	ok, bytes := try_output_array(allocator, prefix.count + separator.count + suffix.count, u8);
	if !ok || !bytes.count {
		return ok, "";
	}


	memcpy(bytes.data, prefix.data, prefix.count);
	if separator.count {
		memcpy(bytes.data + prefix.count, separator.data, separator.count);
	}
	memcpy(bytes.data + prefix.count + separator.count, suffix.data, suffix.count);
	return true, bytes.(string);
}

#scope_file

// Carries the host's authority and initial epoch into writer epoch issuance.
Harness_Writer_Epoch :: struct {
	root: string;
	authority: []u8;
	initial_epoch: u64;
}

// Describes the host's root observation separately from errors returned by the service itself.
Host_Root_Status :: enum {
	DIRECTORY;	// The root denotes a usable directory.
	INVALID;	// The root is not an admissible directory.
	EXHAUSTED;	// The root could not be checked because resources were unavailable.
}

reserve_harness_writer_epoch :: (floor: u64, data: *void) -> u64 {
	writer := data.(*Harness_Writer_Epoch);
	if writer.initial_epoch > floor {
		return writer.initial_epoch;
	}


	ok, epoch := reserve_epoch(writer.root, writer.authority, floor);
	return (ifx ok then epoch else 0);
}

resolve_harness_store :: (key: []u8, data: *void) -> (found: bool, registration: Store_Policy_Registration) {
	if !bytes_equal(key, xx "harness") {
		return false, {};
	}


	return true, data.(*Store_Policy_Registration).*;
}


host_root_status :: (path: string) -> Host_Root_Status {
	#if EPOCH_ISSUER_SUPPORTED {
		native := prepare_native_service_path(path);
		if !native {
			return .EXHAUSTED;
		}


		defer free(native);

		#if OS == .WINDOWS {
			#if TEST_HOOKS {
				if test_host_file_attempt {
					test_host_file_attempt(.ROOT_ATTRIBUTES, path);
				}
			}

			attributes := GetFileAttributesW(native);
			return ifx attributes != INVALID_FILE_ATTRIBUTES && attributes & FILE_ATTRIBUTE_DIRECTORY
				then .DIRECTORY
				else .INVALID;
		} else {
			info: stat_t;
			return ifx stat(native, *info) == 0 && S_ISDIR(info.st_mode)
				then .DIRECTORY
				else .INVALID;
		}
	} else {
		directory, ok := is_directory(path);
		return ifx ok && directory
			then .DIRECTORY
			else .INVALID;
	}
}

try_host_context_registration :: (host: *Harness_Host, relative: string) -> (ok: bool, registration: Context_Registration) {
	allocator := context.allocator;
	path_ok, absolute := try_host_join(allocator, host.root, "/", relative);
	if !path_ok {
		return false, {};
	}


	defer free(absolute.data,, allocator);

	descriptor: []u8;
	{
		slash := find_index_from_right(absolute, #char "/");
		filename_ok, filename := try_host_path_value(absolute);
		if !filename_ok {
			return false, {};
		}


		defer free(filename.code_units.data,, allocator);

		directory_ok, directory := try_host_path_value(slice(absolute, 0, slash));
		if !directory_ok {
			return false, {};
		}


		defer free(directory.code_units.data,, allocator);

		base_ok, base := try_host_path_value(host.root);
		if !base_ok {
			return false, {};
		}


		defer free(base.code_units.data,, allocator);

		paths := Context_Paths.{
			visible_filename = filename,
			visible_directory = directory,
			relative_base = base,
		};
		ok: bool;
		ok, descriptor = syntax_context_descriptor(paths);
		if !ok {
			return false, {};
		}
	}


	identity_ok, identity := try_output_key(allocator, "context", xx SYNTAX_CONTEXT_SCHEMA, descriptor);
	if !identity_ok {
		free(descriptor.data,, allocator);
		return false, {};
	}


	return true, {identity = identity, descriptor = descriptor};
}

find_tracked :: (batch: *Host_Batch, relative: string) -> *Tracked_Document {
	policy_bytes := epoch_bytes_le(HARNESS_POLICY_VERSION);
	policy: []u8 = {data = policy_bytes.data, count = 4};
	fields: [3][]u8;
	for * batch.description.tracked_document_states {
		ok, key := parse_key_into(it.document, fields);
		if (ok && key.tag.(string) == "document" && key.fields.count == fields.count
			&& bytes_equal(key.fields[0], batch.host.provider_namespace)
			&& bytes_equal(key.fields[1], policy)
			&& bytes_equal(key.fields[2], xx relative)
		) {
			return it;
		}
	}


	return null;
}

find_tracked_document :: (batch: *Host_Batch, document: []u8) -> *Tracked_Document {
	for * batch.description.tracked_document_states {
		if bytes_equal(it.document, document) {
			return it;
		}
	}


	return null;
}

try_stage_host_append :: (items: [..]$Item, additional: s64 = 1) -> (ok: bool, staged: [..]Item) {
	if additional < 0 || additional > S64_MAX - items.count {
		return false, items;
	}


	required := items.count + additional;
	if required <= items.allocated {
		return true, items;
	}


	if items.allocated > S64_MAX / 2 {
		return false, items;
	}


	allocator := ifx items.allocator.proc
		then items.allocator
		else context.allocator;
	ok, backing := try_output_array(allocator, max(required, max(4, items.allocated * 2)), Item);
	if !ok {
		return false, items;
	}


	if items.count {
		memcpy(backing.data, items.data, items.count * size_of(Item));
	}

	staged: [..]Item;
	staged.allocator = allocator;
	staged.data = backing.data;
	staged.count = items.count;
	staged.allocated = backing.count;
	return true, staged;
}

commit_host_append :: (items: *[..]$Item, staged: [..]Item) {
	if staged.data != items.data {
		array_free(items.*);
		items.* = staged;
	}
}

// Fills the identity, base, context, binding and a fresh provider revision shared by every event kind:
// Derive these from the batch's captured state so an event cannot silently adopt a later base.
prepare :: (batch: *Host_Batch, relative: string) -> *Document_Event {
	if batch.open_failed || !valid_relative(relative) {
		return null;
	}


	host := batch.host;
	ok, token := issue_token(*host.revisions);
	if !ok {
		return null;
	}


	allocator := context.allocator;
	policy_bytes := epoch_bytes_le(HARNESS_POLICY_VERSION);
	policy: []u8 = {data = policy_bytes.data, count = 4};
	document_ok, document := try_output_key(allocator, "document", host.provider_namespace, policy, xx relative);
	if !document_ok {
		return null;
	}


	token_bytes := epoch_bytes_le(token);
	revision_ok, revision := try_output_key(allocator, "provider-revision", host.provider_namespace, xx host.session_identity, document, token_bytes);
	if !revision_ok {
		free(document.data);
		return null;
	}


	events_ok, events := try_stage_host_append(batch.events);
	if !events_ok {
		free(revision.data);
		free(document.data);
		return null;
	}


	retained := false;
	defer {
		if !retained {
			if events.data != batch.events.data {
				array_free(events);
			}
			free(revision.data);
			free(document.data);
		}
	}

	registration_ok, registration := try_host_context_registration(host, relative);
	if !registration_ok {
		return null;
	}

	registration_retained := false;
	defer {
		if !registration_retained {
			free(registration.identity.data);
			free(registration.descriptor.data);
		}
	}

	context_identity := registration.identity;
	known := false;
	for host.registered {
		if bytes_equal(it, context_identity) {
			context_identity = it;
			known = true;
			break;
		}
	}

	for batch.contexts {
		if bytes_equal(it.identity, context_identity) {
			context_identity = it.identity;
			known = true;
			break;
		}
	}

	tracked := find_tracked_document(batch, document);
	binding: *Document_Binding;
	if !tracked {
		absolute_ok, absolute := try_host_join(allocator, host.root, "/", relative);
		if !absolute_ok {
			return null;
		}


		defer free(absolute.data,, allocator);

		path_ok, path := try_host_path_value(absolute);
		if !path_ok {
			return null;
		}


		binding_ok, bindings := try_output_array(allocator, 1, Document_Binding);
		if !binding_ok {
			free(path.code_units.data,, allocator);
			return null;
		}


		binding = bindings.data;
		binding.* = {document = document, absolute_path = path, provider_policy_version = HARNESS_POLICY_VERSION};
	}


	defer {
		if binding && !retained {
			free(binding.absolute_path.code_units.data);
			free(binding);
		}
	}

	if !known {
		contexts_ok, contexts := try_stage_host_append(batch.contexts);
		if !contexts_ok {
			return null;
		}


		commit_host_append(*batch.contexts, contexts);
		array_add(*batch.contexts, registration);
		registration_retained = true;
	}


	commit_host_append(*batch.events, events);
	retained = true;
	event := array_add(*batch.events);
	event.document = document;
	event.source_context = context_identity;
	event.resulting_provider_revision = revision;
	if tracked {
		event.expected_provider_state = {kind = .REVISION, revision = tracked.provider_revision};
	} else {
		event.binding = binding;
	}

	return event;
}

rollback_host_event :: (batch: *Host_Batch, context_count: s64) {
	event := batch.events[batch.events.count - 1];
	if event.binding {
		free(event.binding.absolute_path.code_units.data);
		free(event.binding);
	}
	free(event.document.data);
	free(event.resulting_provider_revision.data);
	batch.events.count -= 1;
	for context_count..batch.contexts.count - 1 {
		free(batch.contexts[it].identity.data);
		free(batch.contexts[it].descriptor.data);
	}
	batch.contexts.count = context_count;
}

try_host_source_revision :: (bytes: []u8) -> (ok: bool, revision: []u8) {
	version: [4]u8 = [1, 0, 0, 0];
	length := epoch_bytes_le(xx bytes.count);
	digest := digest_128(bytes);
	ok, revision := try_output_key(context.allocator, "source", version, length, digest.bytes);
	return ok, revision;
}

disk_observation :: (host: *Harness_Host, event: *Document_Event, relative: string) -> bool, Disk_Observation {
	ok, token := issue_token(*host.observations);
	if !ok {
		return false, {};
	}


	encoded := epoch_bytes_le(token);
	token_ok, observation_token := try_output_bytes(context.allocator, encoded);
	if !token_ok {
		return false, {};
	}


	provenance := Observation_Provenance.{provider_identity = host.provider_namespace, observation_token = observation_token};
	allocator := context.allocator;
	path_ok, path := try_host_join(allocator, host.root, "/", relative);
	if !path_ok {
		free(observation_token.data);
		return false, {};
	}


	defer free(path.data,, allocator);

	path_ready, file, opened, exists := open_host_disk_file(path);
	if !path_ready {
		free(observation_token.data);
		return false, {};
	}


	if opened {
		defer file_close(*file);

		body_ok, body := try_host_read_file(file);
		if !body_ok {
			free(observation_token.data);
			return false, {};
		}


		revision_ok, revision := try_host_source_revision(body);
		if !revision_ok {
			free(body.data);
			free(observation_token.data);
			return false, {};
		}


		return true, disk_present(
			event.source_context,
			provenance,
			{kind = .INLINE_BYTES, bytes = body},
			revision
		);
	}


	if exists {
		free(observation_token.data);
		return false, {};
	}


	return true, disk_absent(event.source_context, provenance, event.resulting_provider_revision);
}

open_host_disk_file :: (path: string) -> (path_ready: bool, file: File, opened: bool, exists: bool) {
	#if EPOCH_ISSUER_SUPPORTED {
		native := prepare_native_service_path(path);
		if !native {
			return false, {}, false, false;
		}


		defer free(native);

		#if OS == .WINDOWS {
			#if TEST_HOOKS {
				if test_host_file_attempt {
					test_host_file_attempt(.SOURCE_OPEN, path);
				}
			}

			handle := CreateFileW(native, FILE_GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, 0, null);
			if handle != INVALID_HANDLE_VALUE {
				return true, {handle = handle}, true, true;
			}


			ERROR_PATH_NOT_FOUND :: 3;
			native_error := GetLastError();
			missing := native_error == ERROR_FILE_NOT_FOUND || native_error == ERROR_PATH_NOT_FOUND;
			return true, {}, false, !missing;
		} else {
			handle := fopen(native, "rb");
			if handle {
				info: stat_t;
				if fstat(fileno(handle), *info) != 0 || !S_ISREG(info.st_mode) {
					fclose(handle);
					return true, {}, false, true;
				}


				return true, {handle = handle}, true, true;
			}


			return true, {}, false, access(native, 0) == 0;
		}
	} else {
		file, opened := file_open(path, log_errors = false,, temp);
		return true, file, opened, opened || file_exists(path);
	}
}

#if OS == .WINDOWS {
	#import "Windows";
} else #if EPOCH_ISSUER_SUPPORTED {
	#import "POSIX";
}

try_host_read_file :: (file: File) -> (ok: bool, bytes: []u8) {
	length, length_ok := file_length(file);
	if !length_ok || length < 0 {
		return false, [];
	}


	ok, bytes := try_output_array(context.allocator, length, u8);
	if !ok || !length {
		return ok, bytes;
	}


	read_ok, count := file_read(file, bytes.data, length);
	if !read_ok || count != length {
		free(bytes.data);
		return false, [];
	}


	return true, bytes;
}

confirmation :: (host: *Harness_Host, event: *Document_Event, action: Confirmation_Action) -> bool, Host_Confirmation {
	ok, token := issue_token(*host.confirmations);
	if !ok {
		return false, {};
	}


	encoded := epoch_bytes_le(token);
	key_ok, key := try_output_key(context.allocator, "harness-confirmation", host.host_authority, encoded);
	if !key_ok {
		return false, {};
	}

	return true, {
		host_authority = host.host_authority,
		confirmation_token = key,
		document = event.document,
		expected_provider_state = event.expected_provider_state,
		action = action,
	};
}
