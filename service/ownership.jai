/*
Allocation failure must leave the live session usable, including when a caller retries or an allocator delegate reenters the service.
Ownership and charging are explicit so failure paths can unwind without relying on publication order.

This file prepares replacement backing before commit and releases backing through the owning heap.
Preparation outside the session gate can race a state change; the coordinator must revalidate before installing any prepared replacement.
*/

// Records the backing and charge needed to free an owner allocation exactly once.
Owned_Allocation :: struct {
	previous:	*Owned_Allocation;
	next:		*Owned_Allocation;
	size:		s64;
	heap:		*Owned_Heap;
	payload:	*Owned_Payload #align 16;
}

#assert size_of(Owned_Allocation) % 16 == 0;

// Accounts for owner allocations even while allocator delegates run outside the heap gate.
// Holding the gate across a delegate would obstruct reentry; forgetting the pending charge would let another operation spend the same quota.
// The heap keeps those concerns separate.
Owned_Heap :: struct {
	gate:			Mutex;
	service:		*Service;
	delegate:		Allocator;
	first:			*Owned_Allocation;
	allocations:	s64;
	bytes:			s64;
	byte_limit:		s64 = S64_MAX;
	charged_bytes:	s64;
	technical_limit: s64;
	oversized:		*Owned_Payload;
	payload_exceptions: bool;
}

// Tracks provisional and live allocations for one independently retained syntax payload.
Owned_Payload :: struct {
	heap:				*Owned_Heap;
	references:			s64 = 1;
	oversized:			bool;
	pending_exception:	s64;
}

#if TEST_HOOKS {
	service_test_allocator: Allocator;
	owner_heap_test_allocator: Allocator;
}

free_description :: (description: *Session_Description) {
	free(description.capabilities.provider.authority_identity.data);
	free(description.capabilities.tuples.data);
	for description.capabilities.syntax_adapters {
		free(it.data);
	}
	free(description.capabilities.syntax_adapters.data);
	free(description.capabilities.queries.data);
	free(description.capabilities.clock_identity.data);
	free(description.session_identity.data);
	free(description.workspace.data);
	free(description.provider_namespace.data);
	free(description.accepted_frontier.data);
	free(description.clock_identity.data);
	for * description.tracked_document_states {
		free(it.document.data);
		free(it.provider_revision.data);
		free(it.binding.document.data);
		free(it.binding.absolute_path.code_units.data);
		free(it.disk_source_revision.data);
		free(it.disk_context.data);
		free(it.overlay_installation_revision.data);
		free(it.overlay_source_revision.data);
		free(it.overlay_context.data);
	}

	free(description.tracked_document_states.data);
	description.* = {};
}

#scope_module

// Tracks one allocation used to prepare source-batch metadata for cleanup or handoff.
Source_Batch_Metadata_Allocation :: struct {
	session: *Session;
	storage: *Pool;
}

// Keeps allocations needed to commit a source batch separate from provisional metadata.
Source_Batch_Commit_Backing :: struct {
	documents:	[]*Document_State;
	contexts:	[]Admitted_Context;
}

// Tracks provider storage that a source update can prepare before publishing it.
Source_Provider_Backing :: struct {
	model:			*Provider_Model;
	documents:		[]*Document_State;
	contexts:		[]Admitted_Context;
	states_count:	s64;
}

// Holds the backing for the operation describing an admitted source update.
Source_Operation_Backing :: struct {
	storage:		[]*Operation;
	old_storage:	[]*Operation;
}

// Carries prepared storage for joining a source candidate so stale preparation can be discarded.
Source_Candidate_Join_Backing :: struct {
	task:		*Task;
	attempt:	u64;
	operations:	[]*Operation;
	ready:		[]*Task;
}

// Holds the allocations that a source candidate's task needs until publication or rollback.
Source_Candidate_Task_Backing :: struct {
	task:					*Task;
	key:					[]u8;
	world_identity_offset:	s64;
	operations:				[]*Operation;
	tasks:					[]*Task;
	ready:					[]*Task;
}

// Holds the unpublished world backing associated with a source candidate.
Source_Candidate_World_Backing :: struct {
	world:		*World;
	identity:	[] u8;
	worlds:		[] *World;
}

// Records source candidate state that must be rechecked after preparation outside the session gate.
Source_Candidate_Capture :: struct {
	members:		[]Selected_Member;
	key:			[]u8;
	consistency:	Consistency;
	capturable:		bool;
}

// Captures analysis candidate evidence for revalidation before committing prepared output.
Analysis_Candidate_Snapshot :: struct {
	model:		Provider_Model;
	states:		[]Document_State;
	documents:	[]*Document_State;
	contexts:	[]Admitted_Context;
	metadata:	[]u8;
}

// Groups the provisional storage for a source update so each part can be published or unwound.
Source_Update_Backing :: struct {
	operation:	*Operation;
	documents:	[][]u8;
	identity:	[]u8;
}

// Tracks prepared storage for a result that can be delivered without queuing a worker task.
Immediate_Result_Backing :: struct {
	result:		*Query_Result;
	identity:	[]u8;
}

// Holds prepared storage used to publish registrations without allocating under the session gate.
Registration_Backing :: struct {
	slots:				[]Registration_Slot;
	registrations:		[]*Registration;
	registration:		*Registration;
	old_slots:			[]Registration_Slot;
	old_registrations:	[]*Registration;
}

// Tracks provisional waiter storage until admission succeeds or the registration is discarded.
Waiter_Backing :: struct {
	storage:		[]Slot_Reference;
	old_storage:	[]Slot_Reference;
}

// Owns copied description data so an exported description does not borrow mutable session state.
Description_Storage :: struct {
	bytes:	[]u8;
	used:	s64;
}

owner_allocator :: (session: *Session) -> Allocator {
	return {proc = owned_allocate, data = *session.heap};
}

use_owner_memory :: (session: *Session, caller_scope := #scope_caller) #expand {
	previous_allocator := context.allocator;
	previous_output := context.cache_service_output_allocator;
	context.cache_service_output_allocator = previous_allocator;
	context.allocator = owner_allocator(session);
	defer,scope(caller_scope) {
		context.allocator = previous_allocator;
		context.cache_service_output_allocator = previous_output;
	}
}

try_output_array :: (allocator: Allocator, count: s64, $T: Type) -> (ok: bool, array: []T) {
	if count < 0 || count > S64_MAX / size_of(T) {
		return false, [];
	}


	if !count {
		return true, [];
	}


	size := count * size_of(T);
	memory := allocator.proc(.ALLOCATE, size, 0, null, allocator.data);
	if !memory {
		return false, [];
	}


	memset(memory, 0, size);
	return true, {count = count, data = memory.(*T)};
}

try_output_key :: (allocator: Allocator, tag: string, fields: ..[]u8) -> (ok: bool, key: []u8) {
	ok, key := try_output_key_parts(allocator, tag, [], fields);
	return ok, key;
}

try_output_key_parts :: (allocator: Allocator, tag: string, leading: [][]u8, fields: [][]u8) -> (ok: bool, key: []u8) {
	count := measure_key(tag, leading, fields);
	if count < 0 || leading.count > S64_MAX - fields.count {
		return false, [];
	}


	ok, storage := try_output_array(allocator, count, u8);
	if !ok {
		return false, [];
	}


	encoded: [..]u8;
	encoded.data = storage.data;
	encoded.allocated = storage.count;
	append_key_header(*encoded, tag, leading.count + fields.count);
	for leading {
		append_framed(*encoded, it);
	}

	for fields {
		append_framed(*encoded, it);
	}

	assert(encoded.count == storage.count);
	return true, storage;
}

measure_key :: (tag: string, leading: [][]u8, fields: [][]u8 = []) -> s64 {
	HEADER_BYTES :: 8 + KEY_MAGIC.count + 4 + 8 + 8;
	if tag.count < 0 || tag.count > S64_MAX - HEADER_BYTES {
		return -1;
	}


	count := HEADER_BYTES + tag.count;
	for ([][]u8).[leading, fields] {
		for field: it {
			if !measure_key_field(*count, field.count) {
				return -1;
			}
		}
	}


	return count;
}

measure_key_field :: (count: *s64, size: s64) -> bool {
	if count.* < 0 || size < 0 || count.* > S64_MAX - 8 || size > S64_MAX - count.* - 8 {
		return false;
	}


	count.* += 8 + size;
	return true;
}

append_key_header :: (encoded: *[..]u8, tag: string, field_count: s64) {
	append_framed(encoded, xx KEY_MAGIC);
	append_u32_le(encoded, KEY_SCHEMA_VERSION);
	append_framed(encoded, xx tag);
	append_u64_le(encoded, xx field_count);
}

#if TEST_HOOKS {
	shutdown_reserve_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
		session := data.(*Session);
		if mode == .ALLOCATE || mode == .RESIZE {
			attempt := atomic_add(*session.service.shutdown_reserve_attempts, 1) + 1;
			if attempt == session.service.fail_shutdown_reserve_at {
				return null;
			}
		}


		allocator := owner_allocator(session);
		return allocator.proc(mode, size, old_size, old_memory, allocator.data);
	}
}

prepare_shutdown_backing :: (session: *Session) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = shutdown_reserve_allocate, data = session};
	}

	ok, slots := try_output_array(allocator, 2, Registration_Slot);
	if !ok {
		return false;
	}


	session.registry.slots.data = slots.data;
	session.registry.slots.count = slots.count;
	session.registry.slots.allocated = slots.count;
	slots[0] = {generation = 1, kind = .SESSION};
	slots[1] = {generation = 1, kind = .SHUTDOWN};
	registrations_ok, registrations := try_output_array(allocator, 2, *Registration);
	if !registrations_ok {
		return false;
	}


	session.registrations.data = registrations.data;
	session.registrations.count = registrations.count;
	session.registrations.allocated = registrations.count;
	for * registrations {
		ok, storage := try_output_array(allocator, 1, Registration);
		if !ok {
			return false;
		}


		it.* = storage.data;
	}


	operations_ok, operations := try_output_array(allocator, 1, Operation);
	if !operations_ok {
		return false;
	}


	session.shutdown_control = operations.data;
	token: [8]u8;
	identity_ok, identity := try_output_key(allocator, "operation", xx session.identities.session, token);
	if !identity_ok {
		return false;
	}


	session.shutdown_control.identity = xx identity;
	session.shutdown_registration = {
		session = session.identities.session,
		slot = 1,
		generation = 1,
		owner_service = session.service,
		owner_token = session.registry.owner_token,
	};

	return true;
}

try_source_batch_pool :: (allocator: Allocator = context.allocator) -> *Pool {
	ok, storage := try_output_array(allocator, 1, Pool);
	if !ok {
		return null;
	}


	storage.data.* = {};
	return storage.data;
}

try_prepare_pool_block :: (pool: *Pool) -> bool {
	if pool.unused_memblocks {
		return true;
	}


	ok, storage := try_output_array(pool.block_allocator, pool.memblock_size, u8);
	if !ok {
		return false;
	}


	block := storage.data.(type_of(pool.unused_memblocks));
	block.next = null;
	if pool.overwrite_memory {
		header_size :: size_of(type_of(pool.current_memblock.*));
		memset(storage.data + header_size, 0xCC, storage.count - header_size);
	}

	pool.unused_memblocks = block;
	return true;
}

try_source_batch_metadata_storage :: (pool: *Pool, count: s64) -> (ok: bool, storage: []u8) {
	header_size :: size_of(type_of(pool.current_memblock.*));

	if count < 0 {
		return false, [];
	}


	if !count {
		return true, [];
	}


	if (pool.alignment <= 0 || pool.alignment > 0x80000000
		|| (pool.alignment & (pool.alignment - 1))
		|| count > S64_MAX - header_size - (pool.alignment - 1)
	) {
		return false, [];
	}


	if !pool.block_allocator.proc {
		set_allocators(pool);
	}

	if count < pool.oversized_size {
		if count > pool.memblock_size - header_size - (pool.alignment - 1) {
			return false, [];
		}


		offset := (pool.current_pos.(u64) & (pool.alignment - 1).(u64)).(s64);
		bump := (pool.alignment - offset) & (pool.alignment - 1);
		if pool.bytes_left < count + bump && !try_prepare_pool_block(pool) {
			return false, [];
		}
	}


	ok, copied := try_output_array({proc = pool_allocator_proc, data = pool}, count, u8);
	return ok, copied;
}

try_source_batch_metadata :: (pool: *Pool, source: []u8) -> (ok: bool, bytes: []u8) {
	ok, storage := try_source_batch_metadata_storage(pool, source.count);
	if ok && source.count {
		memcpy(storage.data, source.data, source.count);
	}

	return ok, storage;
}

source_batch_metadata_pool_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	if mode == .ALLOCATE || mode == .RESIZE {
		ok, storage := try_source_batch_metadata_storage(data.(*Pool), size);
		if !ok {
			return null;
		}


		if mode == .RESIZE && old_size && size {
			memcpy(storage.data, old_memory, min(old_size, size));
		}

		return storage.data;
	}


	return pool_allocator_proc(mode, size, old_size, old_memory, data);
}

try_source_batch_frontier :: (model: *Provider_Model, allocator: Allocator = context.allocator) -> (ok: bool, frontier: []u8, counter: Identity_Counter) {
	counter := model.frontier_counter;
	ok, token := issue_token(*counter);
	if !ok {
		return false, [], model.frontier_counter;
	}


	encoded: [8]u8;
	for 0..7 {
		encoded[it] = xx ((token >> (8 * it)) & 0xFF);
	}

	identity_ok, identity := try_output_key(allocator, "provider-frontier", model.provider_namespace, xx model.session, encoded);
	if !identity_ok {
		return false, [], model.frontier_counter;
	}


	return true, identity, counter;
}

// Prepare capacity for provider publication without replacing the live arrays.
// They must keep serving the old frontier if a later allocation or validation fails.
try_source_batch_commit :: (
	model: *Provider_Model,
	additional_documents: s64,
	additional_contexts: s64,
	allocator: Allocator = context.allocator
) -> (ok: bool, backing: Source_Batch_Commit_Backing) {
	result: Source_Batch_Commit_Backing;
	if (additional_documents < 0 || additional_contexts < 0
		|| model.documents.count > S64_MAX - additional_documents
		|| model.contexts.count > S64_MAX - additional_contexts
	) {
		return false, result;
	}


	document_count := model.documents.count + additional_documents;
	context_count := model.contexts.count + additional_contexts;
	if document_count > model.documents.allocated {
		capacity := max(8, document_count);
		if model.documents.allocated <= S64_MAX / 2 {
			capacity = max(capacity, model.documents.allocated * 2);
		}

		ok, storage := try_output_array(allocator, capacity, *Document_State);
		if !ok {
			return false, result;
		}


		if model.documents.count {
			memcpy(storage.data, model.documents.data, model.documents.count * size_of(*Document_State));
		}

		result.documents = storage;
	}


	if context_count > model.contexts.allocated {
		capacity := max(8, context_count);
		if model.contexts.allocated <= S64_MAX / 2 {
			capacity = max(capacity, model.contexts.allocated * 2);
		}

		ok, storage := try_output_array(allocator, capacity, Admitted_Context);
		if !ok {
			free(result.documents.data,, allocator);
			return false, {};
		}


		if model.contexts.count {
			memcpy(storage.data, model.contexts.data, model.contexts.count * size_of(Admitted_Context));
		}

		result.contexts = storage;
	}


	return true, result;
}

try_source_batch_references :: (event_count: s64, allocator: Allocator = context.allocator) -> (allocated: bool, references: [..][]u8) {
	result: [..][]u8;
	if event_count < 0 || event_count > S64_MAX / 2 {
		return false, result;
	}


	ok, storage := try_output_array(allocator, event_count * 2, []u8);
	if !ok {
		return false, result;
	}


	result.data = storage.data;
	result.allocated = storage.count;
	result.allocator = allocator;
	return true, result;
}

try_source_batch_revisions :: (existing: *Document_State, allocator: Allocator = context.allocator) -> (allocated: bool, revisions: [..][]u8) {
	result: [..][]u8;
	count := ifx existing
		then existing.used_revisions.count
		else 0;

	if count == S64_MAX {
		return false, result;
	}


	ok, storage := try_output_array(allocator, count + 1, []u8);
	if !ok {
		return false, result;
	}


	result.data = storage.data;
	result.count = count;
	result.allocated = storage.count;
	result.allocator = allocator;
	if existing {
		memcpy(result.data, existing.used_revisions.data, count * size_of([]u8));
	}

	return true, result;
}

try_source_batch_storage :: (model: *Provider_Model, allocator: Allocator = context.allocator) -> bool {
	if model.batch_storage.count < model.batch_storage.allocated {
		return true;
	}


	if model.batch_storage.count > S64_MAX / 2 {
		return false;
	}


	capacity := max(8, model.batch_storage.count * 2);
	ok, storage := try_output_array(allocator, capacity, *Pool);
	if !ok {
		return false;
	}


	previous := model.batch_storage;
	memcpy(storage.data, previous.data, previous.count * size_of(*Pool));
	model.batch_storage.data = storage.data;
	model.batch_storage.allocated = storage.count;
	model.batch_storage.allocator = allocator;
	array_free(previous);
	return true;
}

#if TEST_HOOKS {
	source_batch_revisions_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_revisions");

	source_batch_frontier_allocate			:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_frontier");
	source_batch_commit_allocate			:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_commit");
	source_batch_path_allocate				:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_path");
	source_batch_context_list_allocate		:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_context_list");
	source_batch_reference_list_allocate	:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_reference_list");
	source_batch_state_list_allocate		:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_state_list");
	source_batch_edit_allocate				:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_edit");
	source_batch_source_identity_allocate	:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_source_identity");
	source_batch_source_bytes_allocate		:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_source_bytes");
	source_batch_source_allocate			:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_source");
	source_batch_state_allocate				:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_state");
	source_batch_storage_allocate			:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_storage");
	source_batch_pool_allocate				:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_batch_pool");

	hooked_owner_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void, $hook_prefix: string) -> *void {
		session := data.(*Session);
		if mode == .ALLOCATE || mode == .RESIZE {
			hook := #insert #run tprint("session.faults.%_allocation_hook;", hook_prefix);
			hook_data := #insert #run tprint("session.faults.%_allocation_data;", hook_prefix);
			if hook && !hook(size, hook_data) {
				return null;
			}
		}


		allocator := owner_allocator(session);
		return allocator.proc(mode, size, old_size, old_memory, allocator.data);
	}

	hooked_owner_allocate_with_cleanup :: (
		mode: Allocator_Mode,
		size: s64,
		old_size: s64,
		old_memory: *void,
		data: *void,
		$hook_prefix: string,
		$cleanup_data_kind: string
	) -> *void {
		if mode == .FREE && old_memory {
			session := data.(*Session);
			hook := #insert #run tprint("session.faults.%_cleanup_hook;", hook_prefix);
			if hook {
				hook_data := #insert #run tprint("session.faults.%_%_data;", hook_prefix, cleanup_data_kind);
				hook(size, hook_data);
			}
		}

		return hooked_owner_allocate(mode, size, old_size, old_memory, data, hook_prefix);
	}

	source_batch_metadata_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
		allocation := data.(*Source_Batch_Metadata_Allocation);
		if mode == .ALLOCATE || mode == .RESIZE {
			hook := allocation.session.faults.source_batch_metadata_allocation_hook;
			if hook && !hook(size, allocation.session.faults.source_batch_metadata_allocation_data) {
				return null;
			}
		}


		return source_batch_metadata_pool_allocate(mode, size, old_size, old_memory, allocation.storage);
	}

}

#if TEST_HOOKS {
	source_provider_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "source_provider");
}

prepare_source_provider_backing :: (session: *Session, backing: *Source_Provider_Backing) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_provider_allocate, data = session};
	}

	ok: bool;
	unlock(
		*session.gate,
		#code {
			prepared, storage := try_output_array(allocator, 1, Provider_Model);
			ok = prepared;
			backing.model = storage.data;
		}
	);

	return ok;
}

source_provider_arrays_ready :: (session: *Session, backing: *Source_Provider_Backing) -> bool {
	return backing.documents.count >= session.provider.documents.count
		&& backing.contexts.count >= session.provider.contexts.count;
}

#if TEST_HOOKS {
	source_provider_arrays_allocate :: #bake_arguments hooked_owner_allocate_with_cleanup(
		hook_prefix = "source_provider_arrays",
		cleanup_data_kind = "cleanup",
	);
}

prepare_source_provider_arrays :: (session: *Session, backing: *Source_Provider_Backing) -> bool {
	documents_count := session.provider.documents.count;
	contexts_count := session.provider.contexts.count;
	need_documents := backing.documents.count < documents_count;
	need_contexts := backing.contexts.count < contexts_count;
	candidate: Source_Provider_Backing;
	defer finish_source_provider_backing(session, *candidate);

	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_provider_arrays_allocate, data = session};
	}

	ok := true;
	unlock(
		*session.gate,
		#code {
			if need_documents {
				ok, candidate.documents = try_output_array(allocator, documents_count, *Document_State);
			}

			if ok && need_contexts {
				ok, candidate.contexts = try_output_array(allocator, contexts_count, Admitted_Context);
			}
		}
	);

	if !ok {
		return false;
	}


	if backing.documents.count < session.provider.documents.count && candidate.documents.count >= session.provider.documents.count {
		memcpy(candidate.documents.data, backing.documents.data, backing.states_count * size_of(*Document_State));
		backing.documents, candidate.documents = candidate.documents, backing.documents;
	}

	if backing.contexts.count < session.provider.contexts.count && candidate.contexts.count >= session.provider.contexts.count {
		backing.contexts, candidate.contexts = candidate.contexts, backing.contexts;
	}

	return true;
}

source_provider_states_ready :: (session: *Session, backing: *Source_Provider_Backing) -> bool {
	return backing.states_count == session.provider.documents.count;
}

#if TEST_HOOKS {
	source_provider_states_allocate :: #bake_arguments hooked_owner_allocate_with_cleanup(
		hook_prefix = "source_provider_states",
		cleanup_data_kind = "cleanup",
	);
}

source_provider_revisions_ready :: (session: *Session, backing: *Source_Provider_Backing) -> bool {
	if !source_provider_states_ready(session, backing) {
		return false;
	}


	for session.provider.documents {
		if backing.documents[it_index].used_revisions.allocated < it.used_revisions.count {
			return false;
		}
	}


	return true;
}

#if TEST_HOOKS {
	source_provider_revisions_allocate :: #bake_arguments hooked_owner_allocate_with_cleanup(
		hook_prefix = "source_provider_revisions",
		cleanup_data_kind = "cleanup",
	);
}

finish_source_provider_revisions :: (session: *Session, backing: *Source_Provider_Backing) {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_provider_revisions_allocate, data = session};
	}

	unlock(
		*session.gate,
		#code {
			for 0..backing.states_count - 1 {
				copy := backing.documents[it];
				revisions := copy.used_revisions;
				empty: [..][]u8;
				copy.used_revisions = empty;
				free(revisions.data,, allocator);
			}
		}
	);
}

finish_source_provider_revision_storage :: (session: *Session, storage: [][]u8) {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_provider_revisions_allocate, data = session};
	}

	unlock(
		*session.gate,
		#code {
			free(storage.data,, allocator);
		}
	);
}

prepare_source_provider_revisions :: (session: *Session, backing: *Source_Provider_Backing) -> bool {
	if !source_provider_states_ready(session, backing) {
		return true;
	}


	index := -1;
	count: s64;
	for session.provider.documents {
		if backing.documents[it_index].used_revisions.allocated < it.used_revisions.count {
			index = it_index;
			count = it.used_revisions.count;
			break;
		}
	}

	if index < 0 {
		return true;
	}


	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_provider_revisions_allocate, data = session};
	}

	storage: [][]u8;
	defer finish_source_provider_revision_storage(session, storage);

	ok: bool;
	unlock(
		*session.gate,
		#code {
			ok, storage = try_output_array(allocator, count, []u8);
		}
	);

	if !ok {
		finish_source_provider_revisions(session, backing);
		return false;
	}


	if (
		source_provider_states_ready(session, backing)
		&& index < session.provider.documents.count
		&& storage.count >= session.provider.documents[index].used_revisions.count
	) {
		copy := backing.documents[index];
		old_storage := copy.used_revisions.data;
		old_count := copy.used_revisions.allocated;
		copy.used_revisions.data = storage.data;
		copy.used_revisions.allocated = storage.count;
		copy.used_revisions.allocator = owner_allocator(session);
		storage = {data = old_storage, count = old_count};
	}

	return true;
}

finish_source_provider_states :: (session: *Session, backing: *Source_Provider_Backing) {
	finish_source_provider_revisions(session, backing);
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_provider_states_allocate, data = session};
	}

	unlock(
		*session.gate,
		#code {
			while backing.states_count {
				backing.states_count -= 1;
				free(backing.documents[backing.states_count],, allocator);
				backing.documents[backing.states_count] = null;
			}
		}
	);
}

prepare_source_provider_states :: (session: *Session, backing: *Source_Provider_Backing) -> bool {
	count := session.provider.documents.count;
	if count > backing.documents.count {
		return false;
	}


	allocator := owner_allocator(session);
	revisions_allocator := allocator;
	#if TEST_HOOKS {
		allocator = {proc = source_provider_states_allocate, data = session};
		revisions_allocator = {proc = source_provider_revisions_allocate, data = session};
	}

	ok := true;
	unlock(
		*session.gate,
		#code {
			while backing.states_count > count {
				backing.states_count -= 1;
				free(backing.documents[backing.states_count].used_revisions.data,, revisions_allocator);
				free(backing.documents[backing.states_count],, allocator);
				backing.documents[backing.states_count] = null;
			}

			while backing.states_count < count {
				prepared, storage := try_output_array(allocator, 1, Document_State);
				if !prepared {
					ok = false;
					break;
				}


				backing.documents[backing.states_count] = storage.data;
				backing.states_count += 1;
			}
		}
	);

	if !ok {
		finish_source_provider_states(session, backing);
	}

	return ok;
}

finish_source_provider_backing :: (session: *Session, backing: *Source_Provider_Backing) {
	finish_source_provider_states(session, backing);
	allocator := owner_allocator(session);
	arrays_allocator := allocator;
	#if TEST_HOOKS {
		arrays_allocator = {proc = source_provider_arrays_allocate, data = session};
	}

	unlock(
		*session.gate,
		#code {
			free(backing.model,, allocator);
			free(backing.documents.data,, arrays_allocator);
			free(backing.contexts.data,, arrays_allocator);
		}
	);

	backing.* = {};
}

source_operation_backing_ready :: (session: *Session) -> bool {
	return session.operations.count < session.operations.allocated;
}

finish_source_operation_backing :: (session: *Session, backing: *Source_Operation_Backing) {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_operation_allocate, data = session};
	}

	unlock(
		*session.gate,
		#code {
			free(backing.storage.data,, allocator);
			free(backing.old_storage.data,, allocator);
		}
	);
}

#if TEST_HOOKS {
	source_operation_allocate :: #bake_arguments hooked_owner_allocate_with_cleanup(
		hook_prefix = "source_operation",
		cleanup_data_kind = "allocation",
	);
}

prepare_source_operation_backing :: (session: *Session) -> bool {
	if source_operation_backing_ready(session) {
		return true;
	}


	count := session.operations.count;
	if count >= S64_MAX / 2 {
		return false;
	}


	capacity := max(8, (count + 1) * 2);
	backing: Source_Operation_Backing;
	defer finish_source_operation_backing(session, *backing);

	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_operation_allocate, data = session};
	}

	ok: bool;
	unlock(
		*session.gate,
		#code {
			ok, backing.storage = try_output_array(allocator, capacity, *Operation);
		}
	);

	if !ok {
		return false;
	}


	count = session.operations.count;
	if source_operation_backing_ready(session) || count >= capacity {
		return true;
	}


	memcpy(backing.storage.data, session.operations.data, count * size_of(*Operation));
	backing.old_storage = {data = session.operations.data, count = count};
	session.operations.data = backing.storage.data;
	session.operations.allocated = capacity;
	backing.storage = [];
	return true;
}

#if TEST_HOOKS {
	source_candidate_capture_allocate	:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_candidate_capture");
	source_candidate_world_allocate		:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_candidate_world");
	source_candidate_task_allocate		:: #bake_arguments hooked_owner_allocate(hook_prefix = "source_candidate_task");
}

prepare_source_candidate_join_backing :: (session: *Session, key: []u8, $hold_gate_for_test := false) -> (ok: bool, backing: Source_Candidate_Join_Backing) {
	world := find_candidate_world(session, key);
	if !world || world.state == .PUBLISHED {
		return true, {};
	}


	task := find_candidate_task(session, world);
	if !task {
		return true, {};
	}


	operations_capacity: s64;
	if task.operations.count >= task.operations.allocated {
		operations_capacity = ifx task.operations.count <= S64_MAX / 2 - 1
			then max(8, (task.operations.count + 1) * 2)
			else -1;
	}

	ready_capacity: s64;
	if task.optional && task.phase == .READY && session.ready.count >= session.ready.allocated {
		ready_capacity = ifx session.ready.count <= S64_MAX / 2 - 1
			then max(8, (session.ready.count + 1) * 2)
			else -1;
	}

	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_candidate_join_allocate, data = session};
	}

	attempt := task.attempt;
	ok: bool;
	backing: Source_Candidate_Join_Backing;
	#if hold_gate_for_test {
		#assert TEST_HOOKS;
		ok, backing = try_source_candidate_join_backing(operations_capacity, ready_capacity, allocator);
	} else {
		unlock(
			*session.gate,
			#code {
				ok, backing = try_source_candidate_join_backing(operations_capacity, ready_capacity, allocator);
			}
		);
	}

	backing.task = task;
	backing.attempt = attempt;
	return ok, backing;
}

source_candidate_join_backing_ready :: (session: *Session, key: []u8, backing: *Source_Candidate_Join_Backing) -> bool {
	world := find_candidate_world(session, key);
	if !world || world.state == .PUBLISHED {
		return true;
	}


	task := find_candidate_task(session, world);
	if !task {
		return !backing.task;
	}


	return task == backing.task
		&& task.attempt == backing.attempt
		&& (task.operations.count < task.operations.allocated || backing.operations.count > task.operations.count)
		&& (!task.optional || task.phase != .READY
			|| session.ready.count < session.ready.allocated || backing.ready.count > session.ready.count
		);
}

adopt_source_candidate_join_backing :: (session: *Session, backing: *Source_Candidate_Join_Backing) {
	task := backing.task;
	assert(task.attempt == backing.attempt);
	if task.operations.count >= task.operations.allocated {
		assert(backing.operations.count > task.operations.count);
		previous := task.operations;
		memcpy(backing.operations.data, previous.data, previous.count * size_of(*Operation));
		task.operations.data = backing.operations.data;
		task.operations.allocated = backing.operations.count;
		task.operations.allocator = owner_allocator(session);
		backing.operations = {data = previous.data, count = previous.allocated};
	}

	if task.optional && task.phase == .READY {
		adopt_source_candidate_task_list(*session.ready, *backing.ready, owner_allocator(session));
	}
}

#if TEST_HOOKS {
	source_candidate_join_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "source_candidate_join");
}

try_source_candidate_join_backing :: (
	operations_capacity: s64,
	ready_capacity: s64,
	allocator: Allocator = context.allocator
) -> (ok: bool, backing: Source_Candidate_Join_Backing) {
	if operations_capacity < 0 || ready_capacity < 0 {
		return false, {};
	}


	result: Source_Candidate_Join_Backing;
	accepted := false;
	defer {
		if !accepted {
			free_source_candidate_join_backing(*result, allocator);
		}
	}

	operations_ok, operations := try_output_array(allocator, operations_capacity, *Operation);
	if !operations_ok {
		return false, {};
	}


	result.operations = operations;
	ready_ok, ready := try_output_array(allocator, ready_capacity, *Task);
	if !ready_ok {
		return false, {};
	}


	result.ready = ready;
	accepted = true;
	return true, result;
}

finish_analysis_candidate_join_backing :: (session: *Session, backing: *Source_Candidate_Join_Backing) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free_source_candidate_join_backing(backing, allocator);
		}
	);
}

free_source_candidate_join_backing :: (backing: *Source_Candidate_Join_Backing, allocator: Allocator = context.allocator) {
	free(backing.operations.data,, allocator);
	free(backing.ready.data,, allocator);
	backing.* = {};
}

prepare_query_task_key :: (session: *Session, world: *World, member: s64, backing: *Source_Candidate_Task_Backing) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_candidate_task_allocate, data = session};
	}

	ok: bool;
	unlock(
		*session.gate,
		#code {
			ok, backing.key = try_output_key(
				allocator,
				"execution-task",
				xx session.identities.session,
				xx world.identity,
				xx "QUERY_PAYLOAD",
				world.members[member].document,
				xx "SYNTAX_DIAGNOSTICS"
			);
		}
	);

	return ok;
}

find_query_task :: (session: *Session, key: []u8) -> *Task {
	result: *Task;
	for session.tasks {
		if it.phase != .TERMINAL && bytes_equal(it.key, key) {
			result = it;
		}
	}

	return result;
}

query_new_task_backing_ready :: (session: *Session, backing: *Source_Candidate_Task_Backing) -> bool {
	return !!find_query_task(session, backing.key)
		|| backing.task && backing.operations.count && source_candidate_task_backing_ready(session, backing);
}

query_task_backing_ready :: (
	session: *Session,
	backing: *Source_Candidate_Task_Backing,
	join: *Source_Candidate_Join_Backing
) -> bool {
	task := find_query_task(session, backing.key);
	if task {
		return task.operations.count < task.operations.allocated
			|| join && join.task == task && join.attempt == task.attempt && join.operations.count > task.operations.count;
	}

	return query_new_task_backing_ready(session, backing);
}

prepare_query_task_backing :: (
	session: *Session,
	backing: *Source_Candidate_Task_Backing,
	join: *Source_Candidate_Join_Backing
) -> bool {
	task := find_query_task(session, backing.key);
	if !task {
		return prepare_query_new_task_backing(session, backing);
	}


	assert(!!join);
	if join.task {
		finish_analysis_candidate_join_backing(session, join);
		return true;
	}


	capacity := ifx task.operations.count <= S64_MAX / 2 - 1
		then max(8, (task.operations.count + 1) * 2)
		else -1;
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_candidate_join_allocate, data = session};
	}

	attempt := task.attempt;
	ok: bool;
	unlock(
		*session.gate,
		#code {
			ok, join.* = try_source_candidate_join_backing(capacity, 0, allocator);
		}
	);

	join.task = task;
	join.attempt = attempt;
	return ok;
}

prepare_query_new_task_backing :: (session: *Session, backing: *Source_Candidate_Task_Backing) -> bool {
	if session.tasks.count == S64_MAX || session.ready.count == S64_MAX {
		return false;
	}


	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_candidate_task_allocate, data = session};
	}

	tasks_capacity := ifx session.tasks.count < session.tasks.allocated
		then 0
		else max(8, session.tasks.count + 1);

	ready_capacity := ifx session.ready.count < session.ready.allocated
		then 0
		else max(8, session.ready.count + 1);

	ok := true;
	unlock(
		*session.gate,
		#code {
			if !backing.task {
				ok, storage := try_output_array(allocator, 1, Task);
				backing.task = storage.data;
				if !ok {
					return false;
				}
			}


			if !backing.task.mailbox {
				ok, storage := try_output_array(allocator, 1, Mailbox);
				backing.task.mailbox = storage.data;
				if !ok {
					return false;
				}
			}


			if !backing.operations.count {
				ok, backing.operations = try_output_array(allocator, 1, *Operation);
				if !ok {
					return false;
				}
			}


			if tasks_capacity > backing.tasks.count {
				free(backing.tasks.data,, allocator);
				ok, backing.tasks = try_output_array(allocator, tasks_capacity, *Task);
				if !ok {
					return false;
				}
			}


			if ready_capacity > backing.ready.count {
				free(backing.ready.data,, allocator);
				ok, backing.ready = try_output_array(allocator, ready_capacity, *Task);
			}
		}
	);


	return ok;
}

try_source_candidate_task_backing :: (
	identity: Session_ID,
	world_identity: World_ID,
	tasks_capacity: s64,
	ready_capacity: s64,
	allocator: Allocator = context.allocator
) -> (ok: bool, backing: Source_Candidate_Task_Backing) {
	if tasks_capacity < 0 || ready_capacity < 0 {
		return false, {};
	}


	result: Source_Candidate_Task_Backing;
	accepted := false;
	defer {
		if !accepted {
			free_source_candidate_task_backing(*result, allocator);
		}
	}

	task_ok, tasks := try_output_array(allocator, 1, Task);
	if !task_ok {
		return false, {};
	}


	result.task = tasks.data;
	mailbox_ok, mailboxes := try_output_array(allocator, 1, Mailbox);
	if !mailbox_ok {
		return false, {};
	}


	result.task.mailbox = mailboxes.data;
	key_ok, key := try_output_key(allocator, "execution-task", xx identity, xx world_identity, xx "PARSE_INDEX");
	if !key_ok {
		return false, {};
	}


	result.key = key;
	result.world_identity_offset = key.count - 8 - "PARSE_INDEX".count - world_identity.count;
	operations_ok, operations := try_output_array(allocator, 1, *Operation);
	if !operations_ok {
		return false, {};
	}


	result.operations = operations;
	tasks_ok, task_storage := try_output_array(allocator, tasks_capacity, *Task);
	if !tasks_ok {
		return false, {};
	}


	result.tasks = task_storage;
	ready_ok, ready := try_output_array(allocator, ready_capacity, *Task);
	if !ready_ok {
		return false, {};
	}


	result.ready = ready;
	accepted = true;
	return true, result;
}

source_candidate_task_backing_ready :: (session: *Session, backing: *Source_Candidate_Task_Backing) -> bool {
	return (session.tasks.count < session.tasks.allocated || backing.tasks.count > session.tasks.count)
		&& (session.ready.count < session.ready.allocated || backing.ready.count > session.ready.count);
}

set_source_candidate_task_world :: (backing: *Source_Candidate_Task_Backing, identity: World_ID) {
	memcpy(backing.key.data + backing.world_identity_offset, identity.data, identity.count);
}

adopt_source_candidate_task_list :: (live: *[..] *Task, prepared: *[] *Task, allocator: Allocator) {
	if live.count < live.allocated {
		return;
	}


	assert(prepared.count > live.count);
	previous := live.*;
	memcpy(prepared.data, previous.data, previous.count * size_of(*Task));
	live.data = prepared.data;
	live.allocated = prepared.count;
	live.allocator = allocator;
	prepared.* = {data = previous.data, count = previous.allocated};
}

finish_analysis_candidate_task_backing :: (session: *Session, backing: *Source_Candidate_Task_Backing) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free_source_candidate_task_backing(backing, allocator);
		}
	);
}

free_source_candidate_task_backing :: (backing: *Source_Candidate_Task_Backing, allocator: Allocator = context.allocator) {
	push_allocator(allocator);
	if backing.task {
		free(backing.task.mailbox);
	}

	free(backing.task);
	free(backing.key.data);
	free(backing.operations.data);
	free(backing.tasks.data);
	free(backing.ready.data);
	backing.* = {};
}

try_source_candidate_world_backing :: (
	identity: Session_ID,
	capacity: s64,
	allocator: Allocator = context.allocator
) -> (ok: bool, backing: Source_Candidate_World_Backing) {
	if capacity < 0 {
		return false, {};
	}


	result: Source_Candidate_World_Backing;
	accepted := false;
	defer {
		if !accepted {
			free_source_candidate_world_backing(*result, allocator);
		}
	}

	world_ok, worlds := try_output_array(allocator, 1, World);
	if !world_ok {
		return false, {};
	}


	result.world = worlds.data;
	token: [8] u8;
	identity_ok, encoded := try_output_key(allocator, "world", xx identity, token);
	if !identity_ok {
		return false, {};
	}


	result.identity = encoded;
	storage_ok, storage := try_output_array(allocator, capacity, *World);
	if !storage_ok {
		return false, {};
	}


	result.worlds = storage;
	accepted = true;
	return true, result;
}

source_candidate_world_backing_ready :: (session: *Session, backing: *Source_Candidate_World_Backing) -> bool {
	return session.worlds.count < session.worlds.allocated || backing.worlds.count > session.worlds.count;
}

finish_analysis_candidate_world_backing :: (session: *Session, backing: *Source_Candidate_World_Backing) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free_source_candidate_world_backing(backing, allocator);
		}
	);
}

free_source_candidate_world_backing :: (backing: *Source_Candidate_World_Backing, allocator: Allocator = context.allocator) {
	free(backing.world,, allocator);
	free(backing.identity.data,, allocator);
	free(backing.worlds.data,, allocator);
	backing.* = {};
}

free_analysis_candidate_snapshot :: (snapshot: *Analysis_Candidate_Snapshot, allocator: Allocator = context.allocator) {
	push_allocator(allocator);
	for * snapshot.states {
		source := selected_source(selected_document(it));
		if source {
			release_source(source);
		}
	}

	free(snapshot.states.data,, allocator);
	free(snapshot.documents.data,, allocator);
	free(snapshot.contexts.data,, allocator);
	free(snapshot.metadata.data,, allocator);
	snapshot.* = {};
}

try_analysis_candidate_snapshot :: (
	count: s64,
	metadata_count: s64,
	allocator: Allocator = context.allocator
) -> (ok: bool, snapshot: Analysis_Candidate_Snapshot) {
	if count < 0 || metadata_count < 0 {
		return false, {};
	}


	result: Analysis_Candidate_Snapshot;
	accepted := false;
	defer {
		if !accepted {
			free_analysis_candidate_snapshot(*result, allocator);
		}
	}

	ok: bool;
	ok, result.states = try_output_array(allocator, count, Document_State);
	if !ok {
		return false, {};
	}


	ok, result.documents = try_output_array(allocator, count, *Document_State);
	if !ok {
		return false, {};
	}


	ok, result.contexts = try_output_array(allocator, count, Admitted_Context);
	if !ok {
		return false, {};
	}


	ok, result.metadata = try_output_array(allocator, metadata_count, u8);
	if !ok {
		return false, {};
	}


	accepted = true;
	return true, result;
}

analysis_candidate_metadata_count :: (model: *Provider_Model, documents: [][]u8) -> (ok: bool, count: s64) {
	count: s64;
	for documents {
		state := find_document(model, it);
		if !state {
			return false, 0;
		}


		selected := selected_document(state);
		admitted := find_context(model, selected.syntax_context);
		if !admitted {
			return false, 0;
		}


		consistency: Consistency;
		provenance := selected_provenance(selected);
		if provenance {
			consistency = provenance.consistency;
		}

		counts := s64.[
			state.document.count,
			state.provider_revision.count,
			selected.syntax_context.count,
			admitted.paths.visible_filename.code_units.count,
			consistency.provider_namespace.count,
			consistency.capture_token.count
		];
		for counts {
			if it < 0 || it > S64_MAX - count {
				return false, 0;
			}


			count += it;
		}
	}


	return true, count;
}

analysis_snapshot_bytes :: (snapshot: *Analysis_Candidate_Snapshot, cursor: *s64, bytes: []u8) -> []u8 {
	assert(bytes.count >= 0 && bytes.count <= snapshot.metadata.count - cursor.*);
	result := ([]u8).{data = snapshot.metadata.data + cursor.*, count = bytes.count};
	memcpy(result.data, bytes.data, bytes.count);
	cursor.* += bytes.count;
	return result;
}

stage_analysis_candidate_snapshot :: (model: *Provider_Model, documents: [][]u8, snapshot: *Analysis_Candidate_Snapshot) {
	assert(snapshot.states.count == documents.count);
	cursor: s64;
	for documents {
		state := find_document(model, it);
		selected := selected_document(state);
		admitted := find_context(model, selected.syntax_context);
		context_identity := analysis_snapshot_bytes(snapshot, *cursor, selected.syntax_context);
		copy := Document_State.{
			document = analysis_snapshot_bytes(snapshot, *cursor, state.document),
			provider_revision = analysis_snapshot_bytes(snapshot, *cursor, state.provider_revision),
		};

		consistency: Consistency;
		provenance := selected_provenance(selected);
		if provenance {
			consistency = {
				kind = provenance.consistency.kind,
				provider_namespace = analysis_snapshot_bytes(snapshot, *cursor, provenance.consistency.provider_namespace),
				capture_token = analysis_snapshot_bytes(snapshot, *cursor, provenance.consistency.capture_token),
			};
		}

		source := selected_source(selected);
		if state.has_overlay {
			copy.has_overlay = true;
			copy.overlay = {source = source, syntax_context = context_identity};
		} else {
			copy.disk = {
				kind = state.disk.kind,
				source = source,
				syntax_context = context_identity,
				provenance = {consistency = consistency},
			};
		}

		if source {
			retain_source(source);
		}

		snapshot.states[it_index] = copy;
		snapshot.documents[it_index] = *snapshot.states[it_index];
		snapshot.contexts[it_index] = {
			identity = context_identity,
			paths = {
				visible_filename = {
					encoding = admitted.paths.visible_filename.encoding,
					code_units = analysis_snapshot_bytes(snapshot, *cursor, admitted.paths.visible_filename.code_units),
				},
			},
		};
	}

	assert(cursor == snapshot.metadata.count);
	snapshot.model.documents.data = snapshot.documents.data;
	snapshot.model.documents.count = snapshot.documents.count;
	snapshot.model.documents.allocated = snapshot.documents.count;
	snapshot.model.contexts.data = snapshot.contexts.data;
	snapshot.model.contexts.count = snapshot.contexts.count;
	snapshot.model.contexts.allocated = snapshot.contexts.count;
}

bind_analysis_candidate_capture :: (model: *Provider_Model, documents: [] [] u8, capture: *Source_Candidate_Capture) {
	for * capture.members {
		state := find_document(model, documents[it_index]);
		selected := selected_document(state);
		it.document = state.document;
		it.provider_revision = state.provider_revision;
		it.context_identity = selected.syntax_context;
		if !it_index && capture.consistency.kind == .COHERENT_CAPTURE {
			provenance := selected_provenance(selected);
			assert(!!provenance);
			capture.consistency = provenance.consistency;
		}
	}
}

finish_analysis_candidate_capture :: (
	session: *Session,
	snapshot: *Analysis_Candidate_Snapshot,
	capture: *Source_Candidate_Capture
) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free_source_candidate_capture(capture, allocator);
			free_analysis_candidate_snapshot(snapshot, allocator);
		}
	);
}

try_source_candidate_capture :: (
	model: *Provider_Model,
	identity: Session_ID,
	frontier: []u8,
	documents: [][]u8,
	allocator: Allocator = context.allocator
) -> (ok: bool, capture: Source_Candidate_Capture) {
	result := Source_Candidate_Capture.{capturable = true};
	members_ok, members := try_output_array(allocator, documents.count, Selected_Member);
	if !members_ok {
		return false, {};
	}


	result.members = members;
	accepted := false;
	defer {
		if !accepted {
			free_source_candidate_capture(*result, allocator);
		}
	}

	keys_ok, member_keys := try_output_array(allocator, documents.count, []u8);
	if !keys_ok {
		return false, {};
	}


	defer {
		for member_keys {
			free(it.data,, allocator);
		}

		free(member_keys.data,, allocator);
	}

	coherent := true;
	capture: Consistency;
	for documents {
		state := find_document(model, it);
		selected := selected_document(state);
		provenance := selected_provenance(selected);
		coherent &&= provenance && provenance.consistency.kind == .COHERENT_CAPTURE;
		if coherent {
			coherent = !capture.capture_token.count || bytes_equal(capture.capture_token, provenance.consistency.capture_token);
			capture = provenance.consistency;
		}

		admitted := find_context(model, selected.syntax_context);
		filename_ok, filename := try_path_spelling(admitted.paths.visible_filename, allocator);
		if !filename_ok {
			return false, {};
		}


		member := Selected_Member.{
			document = state.document,
			provider_revision = state.provider_revision,
			context_identity = selected.syntax_context,
			state = xx selected.kind,
			source = selected_source(selected),
			filename = filename,
		};

		members[it_index] = member;
		result.capturable &&= member.state == .PRESENT || member.state == .ABSENT;
		source_revision := ifx member.source then member.source.revision;
		key_ok, key := try_output_key(allocator, "member", member.document, member.provider_revision, member.context_identity, source_revision);
		if !key_ok {
			return false, {};
		}


		member_keys[it_index] = key;
	}


	members_key_ok, members_key := try_output_key(allocator, "members", ..member_keys);
	if !members_key_ok {
		return false, {};
	}


	defer free(members_key.data,, allocator);

	key_ok, key := try_output_key(allocator, "execution-capture", xx identity, frontier, members_key, xx "SYNTAX_INDEX");
	if !key_ok {
		return false, {};
	}


	result.key = key;
	result.consistency = ifx coherent
		then capture
		else .{kind = .IMMUTABLE_CAPTURE};
	accepted = true;
	return true, result;
}

free_source_candidate_capture :: (capture: *Source_Candidate_Capture, allocator: Allocator = context.allocator) {
	for capture.members {
		free(it.filename.data,, allocator);
	}

	free(capture.members.data,, allocator);
	free(capture.key.data,, allocator);
	capture.* = {};
}

#if TEST_HOOKS {
	source_update_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "source_update");
}

prepare_query_operation_identity :: (session: *Session, backing: *Source_Update_Backing) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_update_allocate, data = session};
	}

	prepared := false;
	unlock(
		*session.gate,
		#code {
			token: [8] u8;
			prepared, backing.identity = try_output_key(allocator, "operation", xx session.identities.session, token);
		}
	);

	return prepared;
}

prepare_source_update_backing :: (session: *Session, count: s64, backing: *Source_Update_Backing) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_update_allocate, data = session};
	}

	prepared := false;
	unlock(
		*session.gate,
		#code {
			ok, operations := try_output_array(allocator, 1, Operation);
			if ok {
				backing.operation = operations.data;
				documents_ok, documents := try_output_array(allocator, count, []u8);
				backing.documents = documents;
				if documents_ok {
					token: [8]u8;
					prepared, backing.identity = try_output_key(allocator, "operation", xx session.identities.session, token);
				}
			}
		}
	);

	return prepared;
}

prepare_analysis_document_backing :: (session: *Session, request: Analysis_Request, documents: [][]u8, frontier: *[]u8) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = source_update_allocate, data = session};
	}

	ok := true;
	unlock(
		*session.gate,
		#code {
			for request.documents {
				document_ok, storage := try_output_array(allocator, it.count, u8);
				documents[it_index] = storage;
				if !document_ok {
					ok = false;
					break;
				}
			}

			if ok {
				ok, frontier.* = try_output_array(allocator, request.expected_frontier.count, u8);
			}
		}
	);

	return ok;
}

finish_source_update_backing :: (session: *Session, backing: *Source_Update_Backing) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free(backing.operation,, allocator);
			free(backing.documents.data,, allocator);
			free(backing.identity.data,, allocator);
		}
	);

	backing.* = {};
}

finish_query_operation_backing :: (session: *Session, backing: *Source_Update_Backing) {
	if backing.operation && backing.operation.waiters.data {
		allocator := owner_allocator(session);
		unlock(
			*session.gate,
			#code {
				free(backing.operation.waiters.data,, allocator);
			}
		);
	}

	finish_source_update_backing(session, backing);
}

prepare_immediate_result_backing :: (session: *Session, backing: *Immediate_Result_Backing, asynchronous := false) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = ifx asynchronous
			then Allocator.{proc = query_result_allocate, data = session}
			else .{proc = registration_backing_allocate, data = session};
	}

	prepared := false;
	unlock(
		*session.gate,
		#code {
			ok, storage := try_output_array(allocator, 1, Query_Result);
			if ok {
				backing.result = storage.data;
				token: [8]u8;
				prepared, backing.identity = try_output_key(allocator, "result", xx session.identities.session, token);
			}
		}
	);

	return prepared;
}

#if TEST_HOOKS {
	query_result_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "query_result");
}

finish_immediate_result_backing :: (session: *Session, backing: *Immediate_Result_Backing) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free(backing.result,, allocator);
			free(backing.identity.data,, allocator);
		}
	);

	backing.* = {};
}

registration_backing_ready :: (session: *Session) -> bool {
	return session.registry.free_slots.count
		|| session.registry.slots.count < session.registry.slots.allocated && session.registry.slots.count < session.registrations.count;
}

finish_registration_backing :: (session: *Session, backing: *Registration_Backing) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			push_allocator(allocator);
			free(backing.slots.data);
			free(backing.registrations.data);
			free(backing.registration);
			free(backing.old_slots.data);
			free(backing.old_registrations.data);
		}
	);
}

#if TEST_HOOKS {
	registration_backing_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "registration");
}

prepare_registration_backing :: (session: *Session) -> bool {
	if registration_backing_ready(session) {
		return true;
	}


	count := session.registry.slots.count;
	if count >= S64_MAX / 2 {
		return false;
	}


	capacity := max(8, (count + 1) * 2);
	need_slots := count >= session.registry.slots.allocated;
	need_registrations := count >= session.registrations.allocated;
	need_registration := count >= session.registrations.count;
	backing: Registration_Backing;
	defer finish_registration_backing(session, *backing);

	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = registration_backing_allocate, data = session};
	}

	ok := true;
	unlock(
		*session.gate,
		#code {
			if need_slots {
				ok, backing.slots = try_output_array(allocator, capacity, Registration_Slot);
			}

			if ok && need_registrations {
				ok, backing.registrations = try_output_array(allocator, capacity, *Registration);
			}

			if ok && need_registration {
				registration_ok, storage := try_output_array(allocator, 1, Registration);
				ok = registration_ok;
				backing.registration = storage.data;
			}
		}
	);

	if !ok {
		return false;
	}


	if registration_backing_ready(session) || session.registry.slots.count >= capacity {
		return true;
	}


	count = session.registry.slots.count;
	if count >= session.registry.slots.allocated && !backing.slots.count {
		return true;
	}


	if count >= session.registrations.allocated && !backing.registrations.count {
		return true;
	}


	if count >= session.registrations.count && !backing.registration {
		return true;
	}


	if count >= session.registry.slots.allocated {
		memcpy(backing.slots.data, session.registry.slots.data, count * size_of(Registration_Slot));
		backing.old_slots = {data = session.registry.slots.data, count = count};
		session.registry.slots.data = backing.slots.data;
		session.registry.slots.allocated = backing.slots.count;
		backing.slots = [];
	}

	if count >= session.registrations.allocated {
		memcpy(backing.registrations.data, session.registrations.data, session.registrations.count * size_of(*Registration));
		backing.old_registrations = {data = session.registrations.data, count = session.registrations.count};
		session.registrations.data = backing.registrations.data;
		session.registrations.allocated = backing.registrations.count;
		backing.registrations = [];
	}

	if count >= session.registrations.count {
		array_add(*session.registrations, backing.registration);
		backing.registration = null;
	}

	return true;
}

prepare_ticket_waiter_observation :: (session: *Session, operation: *Operation, backing: *Observation) -> bool {
	operation.registrations += 1;
	defer {
		operation.registrations -= 1;
		reap(session, operation);
	}

	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = ticket_waiter_observation_allocate, data = session};
	}

	prepared := false;
	unlock(
		*session.gate,
		#code {
			ok, identity := try_output_bytes(allocator, xx operation.identity);
			backing.operation_identity = xx identity;
			if !ok {
				return false;
			}


			ok, backing.provider_frontier = try_output_bytes(allocator, operation.update_data.frontier);
			if !ok {
				return false;
			}


			ok, backing.documents = try_output_array(allocator, operation.update_data.documents.count, []u8);
			if !ok {
				return false;
			}


			for operation.update_data.documents {
				ok, backing.documents[it_index] = try_output_bytes(allocator, it);
				if !ok {
					return false;
				}
			}

			token: [8]u8;
			world_identity: []u8;
			ok, world_identity = try_output_key(allocator, "world", xx session.identities.session, token);
			backing.update.world_identity = xx world_identity;
			if !ok {
				return false;
			}


			successor: []u8;
			prepared, successor = try_output_key(allocator, "operation", xx session.identities.session, token);
			backing.update.successor = xx successor;
		}
	);

	backing.kind = .UPDATE;
	return prepared;
}

#if TEST_HOOKS {
	ticket_waiter_observation_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "ticket_waiter_observation");
}

prepare_query_waiter_observation :: (session: *Session, operation: *Operation, backing: *Observation) -> bool {
	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = query_waiter_observation_allocate, data = session};
	}

	prepared := false;
	unlock(
		*session.gate,
		#code {
			token: [8]u8;
			ok, identity := try_output_key(allocator, "operation", xx session.identities.session, token);
			backing.operation_identity = xx identity;
			if !ok {
				return false;
			}


			world_identity: []u8;
			ok, world_identity = try_output_bytes(allocator, xx operation.world.identity);
			backing.world_identity = xx world_identity;
			if !ok {
				return false;
			}


			ok, backing.document = try_output_bytes(allocator, operation.world.members[operation.query_data.member].document);
			if !ok {
				return false;
			}


			ok, backing.context_identity = try_output_bytes(allocator, operation.world.members[operation.query_data.member].context_identity);
			if !ok {
				return false;
			}


			result_identity: []u8;
			prepared, result_identity = try_output_key(allocator, "result", xx session.identities.session, token);
			backing.query.result_identity = xx result_identity;
		}
	);

	backing.kind = .QUERY;
	backing.query_kind = operation.query_data.query_kind;
	return prepared;
}

finish_waiter_observation_backing :: (session: *Session, backing: *Observation) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free_observation(backing,, allocator);
		}
	);
}

#if TEST_HOOKS {
	query_waiter_observation_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "query_waiter_observation");
}

completion_backing_ready :: (session: *Session) -> bool {
	return session.ledger.live[Limit_Name.PENDING_REGISTRATIONS] < session.completions.allocated - session.completions.count;
}

prepare_completion_backing :: (session: *Session) -> bool {
	if completion_backing_ready(session) {
		return true;
	}


	count := session.completions.count;
	pending := session.ledger.live[Limit_Name.PENDING_REGISTRATIONS];
	if pending >= S64_MAX - count || count + pending >= S64_MAX / 2 {
		return false;
	}


	capacity := max(8, (count + pending + 1) * 2);
	backing: Waiter_Backing;
	defer finish_waiter_backing(session, *backing);

	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = completion_backing_allocate, data = session};
	}

	ok: bool;
	unlock(
		*session.gate,
		#code {
			ok, backing.storage = try_output_array(allocator, capacity, Slot_Reference);
		}
	);
	if !ok {
		return false;
	}


	count = session.completions.count;
	pending = session.ledger.live[Limit_Name.PENDING_REGISTRATIONS];
	if completion_backing_ready(session) || pending >= capacity - count {
		return true;
	}


	memcpy(backing.storage.data, session.completions.data, count * size_of(Slot_Reference));
	backing.old_storage = {data = session.completions.data, count = count};
	session.completions.data = backing.storage.data;
	session.completions.allocated = capacity;
	backing.storage = [];
	return true;
}

#if TEST_HOOKS {
	completion_backing_allocate :: #bake_arguments hooked_owner_allocate(hook_prefix = "completion");
}

finish_waiter_backing :: (session: *Session, backing: *Waiter_Backing) {
	allocator := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free(backing.storage.data,, allocator);
			free(backing.old_storage.data,, allocator);
		}
	);
}

lookup_waiter_source :: (session: *Session, source: Handle($K)) -> (current: *Session, registration: *Registration) {
	current, registration := lookup_pinned(session, source);
	#if TEST_HOOKS {
		if (
			!current && session.faults.allow_stale_waiter_source
			&& source.slot < xx session.registry.slots.count
			&& session.registry.slots[source.slot].live
			&& session.registry.slots[source.slot].kind == K
		) {
			current = session;
			registration = session.registrations[source.slot];
		}
	}

	return current, registration;
}

prepare_waiter_backing :: (session: *Session, source: Handle($K), operation: *Operation) -> bool {
	#assert K == .TICKET || K == .WORLD;
	count := operation.waiters.count;
	if count < operation.waiters.allocated {
		return true;
	}


	if count >= S64_MAX / 2 {
		return false;
	}


	capacity := max(8, (count + 1) * 2);
	backing: Waiter_Backing;
	defer finish_waiter_backing(session, *backing);

	allocator := owner_allocator(session);
	#if TEST_HOOKS {
		allocator = {proc = registration_backing_allocate, data = session};
	}

	ok: bool;
	unlock(
		*session.gate,
		#code {
			ok, backing.storage = try_output_array(allocator, capacity, Slot_Reference);
		}
	);

	current, registration := lookup_waiter_source(session, source);
	if !current {
		return ok;
	}


	#if K == .TICKET {
		operation = registration.operation;
		if operation.terminal {
			return ok;
		}
	}


	if !ok {
		return false;
	}


	count = operation.waiters.count;
	if count < operation.waiters.allocated || count >= capacity {
		return true;
	}


	memcpy(backing.storage.data, operation.waiters.data, count * size_of(Slot_Reference));
	backing.old_storage = {data = operation.waiters.data, count = count};
	operation.waiters.data = backing.storage.data;
	operation.waiters.allocated = capacity;
	backing.storage = [];
	return true;
}

issue_shutdown_identity :: (session: *Session) -> (ok: bool, identity: Operation_ID) {
	ok, token := issue_token(*session.identities.operation_counter);
	if !ok {
		return false, [];
	}


	identity := session.shutdown_control.identity;
	for 0..7 {
		identity[identity.count - 8 + it] = xx ((token >> (8 * it)) & 0xFF);
	}

	return true, identity;
}

try_output_bytes :: (allocator: Allocator, source: []u8) -> (ok: bool, bytes: []u8) {
	ok, bytes := try_output_array(allocator, source.count, u8);
	if ok && source.count {
		memcpy(bytes.data, source.data, source.count);
	}

	return ok, bytes;
}

try_output_argument_error :: (
	allocator: Allocator,
	rule: Argument_Rule,
	name: string,
	index: s64 = -1,
	nested_field: string = ""
) -> Operation_Error {
	ok, path := try_output_array(allocator, ifx index >= 0 || nested_field.count then 2 else 1, Path_Step);
	if !ok {
		return {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	path[0] = {kind = .FIELD, name = name};
	if index >= 0 {
		path[1] = {kind = .ELEMENT, index = index};
	} else if nested_field.count {
		path[1] = {kind = .FIELD, name = nested_field};
	}

	return {code = .INVALID_ARGUMENT, rule = rule, path = path};
}

try_output_operation_error :: (allocator: Allocator, source: Operation_Error) -> (ok: bool, error: Operation_Error) {
	path_ok, path := try_output_array(allocator, source.path.count, Path_Step);
	if !path_ok {
		return false, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	if source.path.count {
		memcpy(path.data, source.path.data, source.path.count * size_of(Path_Step));
	}

	document_ok, document := try_output_bytes(allocator, source.document);
	if !document_ok {
		free(path.data,, allocator);
		return false, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	output := source;
	output.path = path;
	output.document = document;
	return true, output;
}

open_argument_error :: (service: *Service, rule: Argument_Rule, name: string) -> Operation_Error {
	allocator := context.allocator;
	#if TEST_HOOKS {
		if service.cached_open_argument_allocator {
			allocator = output_allocator();
		}
	}

	error := try_output_argument_error(allocator, rule, name);
	#if TEST_HOOKS {
		if error.code == .ADMISSION_DENIED && service.allow_failed_open_argument {
			error = {code = .INVALID_ARGUMENT, rule = rule};
		}
	}

	return error;
}

export_argument_error :: (
	session: *Session,
	handle: Handle($K),
	rule: Argument_Rule,
	name: string,
	index: s64 = -1,
	nested_field: string = ""
) -> Operation_Error {
	allocator := output_allocator();
	error: Operation_Error;
	unlock(
		*session.gate,
		#code {
			error = try_output_argument_error(allocator, rule, name, index, nested_field);
		}
	);

	owner, registration := lookup_pinned(session, handle);
	live := !!owner;
	#if TEST_HOOKS {
		live ||= session.faults.allow_stale_argument_error;
		if error.code == .ADMISSION_DENIED && session.faults.allow_failed_argument_error {
			error = {code = .INVALID_ARGUMENT, rule = rule};
		}
	}

	if !live {
		unlock(
			*session.gate,
			#code {
				free(error.path.data,, allocator);
			}
		);

		return stale(K);
	}


	return error;
}

export_bytes :: (
	session: *Session,
	handle: Handle($K),
	source: []u8,
	backing: $Backing
) -> (ok: bool, bytes: []u8, error: Operation_Error) {
	allocator := output_allocator();
	#if Backing == *Operation {
		backing.registrations += 1;
	} else {
		#assert Backing == *World;
		backing.references += 1;
	}

	ok: bool;
	output: []u8;
	unlock(
		*session.gate,
		#code {
			ok, output = try_output_bytes(allocator, source);
		}
	);

	#if Backing == *Operation {
		backing.registrations -= 1;
		reap(session, backing);
	} else {
		release_world(session, backing);
	}

	owner, registration := lookup_pinned(session, handle);
	live := !!owner;
	#if TEST_HOOKS {
		live ||= session.faults.allow_stale_byte_export;
	}

	if !live {
		unlock(
			*session.gate,
			#code {
				free(output.data,, allocator);
			}
		);

		return false, [], stale(K);
	}


	if !ok {
		return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	return true, output, {};
}

export_query_terminal :: (session: *Session, handle: Handle(.WORLD), observation: Observation) -> (ok: bool, start: Query_Start, error: Operation_Error) {
	ok, output, error := export_observation(session, handle, observation);
	#if TEST_HOOKS {
		if !ok && error.code == .ADMISSION_DENIED && session.faults.allow_failed_terminal_query {
			return true, {kind = .TERMINAL}, {};
		}
	}


	if !ok {
		return false, {}, error;
	}


	return true, {kind = .TERMINAL, observation = output}, {};
}

export_world_observation :: (
	session: *Session,
	handle: Handle($K),
	observation: Observation,
	operation: *Operation
) -> (ok: bool, acquisition: World_Acquisition, error: Operation_Error) {
	#if K != .SESSION {
		if observation.kind != .PENDING {
			ok, output, error := export_observation(session, handle, observation);
			if !ok {
				return false, {}, error;
			}


			return true, {kind = .UNAVAILABLE, unavailable = .UPDATE_TERMINAL, observation = output}, {};
		}
	}


	assert(observation.kind == .PENDING);
	ok, identity, error := export_bytes(session, handle, xx observation.operation_identity, operation);
	if !ok {
		return false, {}, error;
	}


	return true, {kind = .PENDING, operation_identity = xx identity}, {};
}

try_output_tracked_document :: (
	allocator: Allocator,
	source: Tracked_Document,
	measure: *Description_Storage = null
) -> (ok: bool, document: Tracked_Document) {
	result := source;
	result.document = [];
	result.provider_revision = [];
	result.binding.document = [];
	result.binding.absolute_path.code_units = [];
	result.disk_source_revision = [];
	result.disk_context = [];
	result.overlay_installation_revision = [];
	result.overlay_source_revision = [];
	result.overlay_context = [];
	sources := ([]u8).[
		source.document,
		source.provider_revision,
		source.binding.document,
		source.binding.absolute_path.code_units,
		source.disk_source_revision,
		source.disk_context,
		source.overlay_installation_revision,
		source.overlay_source_revision,
		source.overlay_context,
	];

	destinations := (*[]u8).[
		*result.document,
		*result.provider_revision,
		*result.binding.document,
		*result.binding.absolute_path.code_units,
		*result.disk_source_revision,
		*result.disk_context,
		*result.overlay_installation_revision,
		*result.overlay_source_revision,
		*result.overlay_context,
	];

	for sources {
		if measure {
			if it.count && reserve_description_storage(measure, it.count) < 0 {
				return false, {};
			}


			continue;
		}


		ok, bytes := try_output_bytes(allocator, it);
		if !ok {
			for destinations {
				free(it.*.data,, allocator);
			}

			return false, {};
		}


		destinations[it_index].* = bytes;
	}


	return true, result;
}

reserve_description_storage :: (storage: *Description_Storage, size: s64) -> s64 {
	alignment :: size_of(*void);
	if storage.used > S64_MAX - (alignment - 1) {
		return -1;
	}


	offset := (storage.used + alignment - 1) & ~(alignment - 1);
	if size < 0 || size > S64_MAX - offset {
		return -1;
	}


	storage.used = offset + size;
	return offset;
}

description_storage_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	if mode != .ALLOCATE {
		return null;
	}

	storage := data.(*Description_Storage);
	offset := reserve_description_storage(storage, size);
	return ifx offset >= 0 && storage.used <= storage.bytes.count then storage.bytes.data + offset;
}

try_output_description :: (
	allocator: Allocator,
	source: Session_Description,
	documents: []*Document_State = [],
	measure: *Description_Storage = null
) -> (ok: bool, description: Session_Description) {
	result := source;
	result.session_identity = [];
	result.workspace = [];
	result.provider_namespace = [];
	result.accepted_frontier = [];
	result.clock_identity = [];
	result.capabilities.provider.authority_identity = [];
	result.capabilities.clock_identity = [];
	result.capabilities.tuples = [];
	result.capabilities.syntax_adapters = [];
	result.capabilities.queries = [];
	result.tracked_document_states = [];
	sources := ([]u8).[
		xx source.session_identity,
		source.workspace,
		source.provider_namespace,
		source.accepted_frontier,
		source.clock_identity,
		source.capabilities.provider.authority_identity,
		source.capabilities.clock_identity,
	];

	destinations := (*[]u8).[
		xx (*result.session_identity),
		*result.workspace,
		*result.provider_namespace,
		*result.accepted_frontier,
		*result.clock_identity,
		*result.capabilities.provider.authority_identity,
		*result.capabilities.clock_identity,
	];

	for sources {
		if measure {
			if it.count && reserve_description_storage(measure, it.count) < 0 {
				return false, {};
			}


			continue;
		}


		ok, bytes := try_output_bytes(allocator, it);
		if !ok {
			free_description(*result,, allocator);
			return false, {};
		}


		destinations[it_index].* = bytes;
	}


	if measure {
		for s64.[source.capabilities.tuples.count * size_of(Schema_Tuple), source.capabilities.queries.count * size_of(Query_Kind), source.capabilities.syntax_adapters.count * size_of([]u8)] {
			if it && reserve_description_storage(measure, it) < 0 {
				return false, {};
			}
		}


		for source.capabilities.syntax_adapters {
			if it.count && reserve_description_storage(measure, it.count) < 0 {
				return false, {};
			}
		}
	} else {
		ok:, result.capabilities.tuples = try_output_array(allocator, source.capabilities.tuples.count, Schema_Tuple);
		if ok {
			for source.capabilities.tuples {
				result.capabilities.tuples[it_index] = it;
			}
			ok, result.capabilities.queries = try_output_array(allocator, source.capabilities.queries.count, Query_Kind);
		}
		if ok {
			for source.capabilities.queries {
				result.capabilities.queries[it_index] = it;
			}
			ok, result.capabilities.syntax_adapters = try_output_array(allocator, source.capabilities.syntax_adapters.count, []u8);
		}
		if ok {
			for source.capabilities.syntax_adapters {
				ok, result.capabilities.syntax_adapters[it_index] = try_output_bytes(allocator, it);
				if !ok {
					break;
				}
			}
		}

		if !ok {
			free_description(*result,, allocator);
			return false, {};
		}
	}


	count := ifx documents.count
		then documents.count
		else source.tracked_document_states.count;
	if measure {
		if count > S64_MAX / size_of(Tracked_Document) || (count && reserve_description_storage(measure, count * size_of(Tracked_Document)) < 0) {
			return false, {};
		}
	} else {
		ok:, result.tracked_document_states = try_output_array(allocator, count, Tracked_Document);
		if !ok {
			free_description(*result,, allocator);
			return false, {};
		}


		for source.tracked_document_states {
			ok, result.tracked_document_states[it_index] = try_output_tracked_document(allocator, it);
			if !ok {
				free_description(*result,, allocator);
				return false, {};
			}
		}
	}


	for documents {
		tracked := Tracked_Document.{
			document = it.document,
			provider_revision = it.provider_revision,
			binding = it.binding,
			disk_kind = it.disk.kind,
			disk_source_revision = ifx it.disk.source then it.disk.source.revision,
			disk_context = it.disk.syntax_context,
			has_overlay = it.has_overlay,
			overlay_installation_revision = it.overlay.installation_revision,
			overlay_source_revision = ifx it.has_overlay then it.overlay.source.revision,
			overlay_context = it.overlay.syntax_context,
			overlay_origin = it.overlay.origin,
			selection = selected_document(it).selection,
		};

		ok, copy := try_output_tracked_document(allocator, tracked, measure);
		if !ok {
			if !measure {
				free_description(*result,, allocator);
			}
			return false, {};
		}


		if !measure {
			result.tracked_document_states[it_index] = copy;
		}
	}


	if measure {
		assert(!source.tracked_document_states.count);
		return true, {};
	}


	if documents.count {
		tracked := result.tracked_document_states;
		for index: 1..tracked.count - 1 {
			position := index;
			while position > 0 && compare_canonical(tracked[position - 1].document, tracked[position].document) > 0 {
				tracked[position - 1], tracked[position] = tracked[position], tracked[position - 1];
				position -= 1;
			}
		}
	}


	return true, result;
}

try_output_observation :: (
	allocator: Allocator,
	source: Observation,
	measure: *Description_Storage = null
) -> (ok: bool, observation: Observation) {
	result := source;
	result.operation_identity = [];
	result.provider_frontier = [];
	result.documents = [];
	result.update.world_identity = [];
	result.update.successor = [];
	result.world_identity = [];
	result.document = [];
	result.context_identity = [];
	result.query.result_identity = [];

	sources := ([]u8).[
		xx source.operation_identity,
		source.provider_frontier,
		xx source.update.world_identity,
		xx source.update.successor,
		xx source.world_identity,
		source.document,
		source.context_identity,
		xx source.query.result_identity,
	];
	destinations := (*[]u8).[
		xx (*result.operation_identity),
		*result.provider_frontier,
		xx (*result.update.world_identity),
		xx (*result.update.successor),
		xx (*result.world_identity),
		*result.document,
		*result.context_identity,
		xx (*result.query.result_identity),
	];

	if measure {
		for sources {
			if it.count && reserve_description_storage(measure, it.count) < 0 {
				return false, {};
			}
		}


		count := source.documents.count;
		if count > S64_MAX / size_of([]u8) || (count && reserve_description_storage(measure, count * size_of([]u8)) < 0) {
			return false, {};
		}


		for source.documents {
			if it.count && reserve_description_storage(measure, it.count) < 0 {
				return false, {};
			}
		}


		return true, {};
	}


	for sources {
		ok, bytes := try_output_bytes(allocator, it);
		if !ok {
			free_observation(*result,, allocator);
			return false, {};
		}


		destinations[it_index].* = bytes;
	}


	ok:, result.documents = try_output_array(allocator, source.documents.count, []u8);
	if !ok {
		free_observation(*result,, allocator);
		return false, {};
	}


	for source.documents {
		ok, result.documents[it_index] = try_output_bytes(allocator, it);
		if !ok {
			free_observation(*result,, allocator);
			return false, {};
		}
	}


	return true, result;
}

free_output_records :: (allocator: Allocator, records: []Completion_Record) {
	for * records {
		free_observation(*it.observation,, allocator);
	}

	free(records.data,, allocator);
}

try_output_records :: (allocator: Allocator, snapshots: []Completion_Record) -> (ok: bool, records: []Completion_Record) {
	ok, records := try_output_array(allocator, snapshots.count, Completion_Record);
	if !ok {
		return false, [];
	}


	for snapshots {
		records[it_index].registration = it.registration;
		ok, records[it_index].observation = try_output_observation(allocator, it.observation);
		if !ok {
			free_output_records(allocator, records);
			return false, [];
		}
	}


	return true, records;
}

release_drain_copies :: (
	session: *Session,
	storage: []u8,
	records: []Completion_Record,
	returned: s64,
	allocator: Allocator
) {
	owner := owner_allocator(session);
	unlock(
		*session.gate,
		#code {
			free(storage.data,, owner);
			if returned {
				for returned..records.count - 1 {
					free_observation(*records[it].observation,, allocator);
				}
			} else {
				free_output_records(allocator, records);
			}
		}
	);
}

export_observation :: (
	session: *Session,
	handle: Handle($K),
	source: Observation,
	waiter_operation: *Operation = null
) -> (ok: bool, observation: Observation, error: Operation_Error) {
	#assert K == .TICKET || K == .WAITER || K == .WORLD || K == .SHUTDOWN;
	allocator := output_allocator();
	operation: *Operation;
	waiter_pin: Waiter_Observation_Pin;
	#if K == .TICKET {
		operation = session.registrations[handle.slot].operation;
		operation.registrations += 1;
	} else #if K == .WAITER {
		waiter := session.registrations[handle.slot];
		if waiter.terminal && !waiter_operation {
			waiter_pin.next = waiter.observation_pins;
			if waiter_pin.next {
				waiter_pin.next.previous = *waiter_pin;
			}

			waiter.observation_pins = *waiter_pin;
		} else {
			operation = waiter.operation;
			operation.registrations += 1;
		}
	} else #if K == .WORLD {
		world := session.registrations[handle.slot].world;
		world.references += 1;
	}


	ok: bool;
	output: Observation;
	unlock(
		*session.gate,
		#code {
			ok, output = try_output_observation(allocator, source);
		}
	);

	#if K == .TICKET || K == .WAITER {
		if operation {
			operation.registrations -= 1;
			reap(session, operation);
		} else #if K == .WAITER {
			if waiter_pin.next {
				waiter_pin.next.previous = waiter_pin.previous;
			}

			if waiter_pin.previous {
				waiter_pin.previous.next = waiter_pin.next;
			} else if !waiter_pin.retired {
				session.registrations[handle.slot].observation_pins = waiter_pin.next;
			} else if waiter_pin.next {
				waiter_pin.next.retired = true;
			} else {
				finish_waiter_observation_backing(session, *source);
			}
		}
	} else #if K == .WORLD {
		release_world(session, world);
	}

	live, registration := lookup_pinned(session, handle);
	#if TEST_HOOKS && K == .WORLD {
		if session.faults.allow_stale_terminal_query {
			live = session;
		}
	}

	if !live {
		unlock(
			*session.gate,
			#code {
				free_observation(*output,, allocator);
			}
		);

		return false, {}, stale(K);
	}


	if !ok {
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	return true, output, {};
}

output_allocator :: () -> Allocator {
	return ifx context.cache_service_output_allocator.proc
		then context.cache_service_output_allocator
		else context.allocator;
}

owned_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	return allocate_owned(mode, size, old_size, old_memory, data.(*Owned_Heap));
}

owned_payload_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	payload := data.(*Owned_Payload);
	return allocate_owned(mode, size, old_size, old_memory, payload.heap, payload);
}

release_owned_payload :: (payload: *Owned_Payload) -> bool {
	heap := payload.heap;
	retire: bool;
	oversized: bool;
	lock(*heap.gate, #code {
		oversized = payload.oversized;
		payload.references -= 1;
		retire = !payload.references;
		if retire && heap.oversized == payload {
			heap.oversized = null;
		}
	});
	if retire {
		free(payload,, Allocator.{proc = owned_allocate, data = heap});
	}

	return oversized;
}

allocate_owned :: (
	mode: Allocator_Mode,
	size: s64,
	old_size: s64,
	old_memory: *void,
	heap: *Owned_Heap,
	payload: *Owned_Payload = null
) -> *void {
	if mode != .ALLOCATE && mode != .RESIZE && mode != .FREE {
		return heap.delegate.proc(mode, size, old_size, old_memory, heap.delegate.data);
	}


	if size < 0 || size > S64_MAX - size_of(Owned_Allocation) {
		return null;
	}


	result: *Owned_Allocation;
	old: *Owned_Allocation;
	if mode != .FREE {
		charged := size + size_of(Owned_Allocation);
		claimed := false;
		lock(
			*heap.gate,
			#code {
				if charged > heap.byte_limit - heap.charged_bytes {
					if (
						!payload || !heap.payload_exceptions
						|| charged > heap.technical_limit - heap.charged_bytes
						|| (heap.oversized && heap.oversized != payload)
					) {
						return null;
					}


					claimed = true;
					heap.oversized = payload;
					payload.pending_exception += 1;
				}


				heap.charged_bytes += charged;
				if payload {
					payload.references += 1;
				}
			}
		);

		result = heap.delegate.proc(.ALLOCATE, charged, 0, null, heap.delegate.data).(*Owned_Allocation);
		if !result {
			lock(
				*heap.gate,
				#code {
					heap.charged_bytes -= charged;
					if claimed {
						payload.pending_exception -= 1;
						if !payload.pending_exception && !payload.oversized {
							heap.oversized = null;
						}
					}
				}
			);
			if payload {
				release_owned_payload(payload);
			}

			return null;
		}


		if claimed {
			lock(*heap.gate, #code {
				payload.pending_exception -= 1;
				payload.oversized = true;
			});
		}
	}


	lock(
		*heap.gate,
		#code {
			if old_memory {
				old = (old_memory.(*u8) - size_of(Owned_Allocation)).(*Owned_Allocation);
				assert(old.heap == heap, "\e[91Released an allocation through the wrong owner.\e[0m");
			}

			if result {
				result.* = {size = size, next = heap.first, heap = heap, payload = payload};
				if heap.first {
					heap.first.previous = result;
				}

				heap.first = result;
				heap.allocations += 1;
				heap.bytes += size;
				#if TEST_HOOKS {
					atomic_add(*heap.service.owned_allocations, 1);
					atomic_add(*heap.service.owned_bytes, size);
				}

				if old {
					memcpy(result.(*u8) + size_of(Owned_Allocation), old_memory, min(size, old.size));
				}
			}

			if old {
				if old.previous {
					old.previous.next = old.next;
				} else {
					heap.first = old.next;
				}

				if old.next {
					old.next.previous = old.previous;
				}

				heap.allocations -= 1;
				heap.bytes -= old.size;
				#if TEST_HOOKS {
					atomic_add(*heap.service.owned_allocations, -1);
					atomic_add(*heap.service.owned_bytes, -old.size);
				}
			}
		}
	);

	if old {
		charged := old.size + size_of(Owned_Allocation);
		old_payload := old.payload;
		heap.delegate.proc(.FREE, 0, charged, old, heap.delegate.data);
		lock(
			*heap.gate,
			#code {
				heap.charged_bytes -= charged;
			}
		);
		if old_payload {
			release_owned_payload(old_payload);
		}
	}

	return ifx result then result.(*u8) + size_of(Owned_Allocation);
}

release_owner_heap :: (heap: *Owned_Heap) {
	while heap.first {
		allocation := heap.first;
		heap.first = allocation.next;
		#if TEST_HOOKS {
			atomic_add(*heap.service.owned_allocations, -1);
			atomic_add(*heap.service.owned_bytes, -allocation.size);
		}
		heap.delegate.proc(.FREE, 0, allocation.size + size_of(Owned_Allocation), allocation, heap.delegate.data);
	}

	heap.allocations = 0;
	heap.bytes = 0;
	heap.charged_bytes = 0;
	destroy(*heap.gate);
}
