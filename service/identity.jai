/*
Identity and lifetime are different: recognizing an object is not permission to use a retired registration.
Slots can be recycled without making an old handle name a new object.

Typed handles and generation-checked registrations distinguish live objects; incarnation and session identities keep separate lifetimes from aliasing each other.
Persisted content identity is handled by the canonical and store layers.
*/

// Live identity allocation (CACHE_CONTRACTS.md milestone 3) and generation-checked handle registrations (milestone 2).

U64_MAX : u64 : 0xFFFF_FFFF_FFFF_FFFF;
S64_MAX : s64 : 0x7FFF_FFFF_FFFF_FFFF;

Session_ID		:: #type,distinct []u8;
World_ID		:: #type,distinct []u8;
Result_ID		:: #type,distinct []u8;
Operation_ID	:: #type,distinct []u8;

// Issues 1, 2, ... once each; retires at U64_MAX instead of wrapping.
// Issues identities in one domain without silently reusing values on exhaustion.
Identity_Counter :: struct {
	next: u64 = 1;
}

// Identifies a service instance so handles cannot cross service lifetimes unnoticed.
Service_Incarnation :: struct {
	namespace:			[]u8;
	session_counter:	Identity_Counter;
}

// Keeps the counters for distinct session-local identity domains together.
Session_Identities :: struct {
	session:			Session_ID;
	world_counter:		Identity_Counter;
	result_counter:		Identity_Counter;
	operation_counter:	Identity_Counter;
}

// Names a registration, not the address of its backing object.
// The kind prevents accidental use by the wrong operation; the session and generation distinguish a live registration from a stale copy after slot reuse.
// The service still has to validate and pin the lookup before use.
Handle :: struct (KIND: Handle_Kind) {
	session:		Session_ID;
	slot:			u64;
	generation:		u64;
	owner_service:	*void;
	owner_token:	u64;
}

// Tracks a registration slot and the generation needed to distinguish reuse from a live handle.
Registration_Slot :: struct {
	generation:	u64;
	next_free:	u64;
	kind:		Handle_Kind;
	live:		bool;
	retired:	bool;
}

// Tracks reusable registration slots so retirement need not force registry growth.
Free_Registration_Slots :: struct {
	head:	u64;
	count:	s64;
}

// Slots are zero-based and start at generation 1; a reused slot gets the next generation, and a slot whose generation reaches U64_MAX is retired permanently.
// Maps handle registrations to live storage and rejects stale identities after retirement.
Handle_Registry :: struct {
	session:		Session_ID;
	owner_service:	*void;
	owner_token:	u64;
	slots:			[..]Registration_Slot;
	free_slots:		Free_Registration_Slots;
}

// Separates registration domains so a handle for one resource cannot be accepted for another.
Handle_Kind :: enum u8 {
	SESSION;	// Registration for an open coordinator session.
	WORLD;		// Registration retaining a published world.
	TICKET;		// Registration observing an accepted update.
	WAITER;		// Registration observing or cancelling an individual wait.
	RESULT;		// Registration retaining an available query result.
	SHUTDOWN;	// Registration observing session shutdown.
}

issue_token :: (counter: *Identity_Counter) -> bool, u64 {
	if counter.next == U64_MAX {
		return false, 0;
	}


	value := counter.next;
	counter.next += 1;
	return true, value;
}

// One per service bootstrap; `epoch` must come from the trusted issuer and never repeat for this authority.
make_service_incarnation :: (authority_namespace: []u8, epoch: u64) -> Service_Incarnation {
	encoded := epoch_bytes_le(epoch);
	return {namespace = make_key("service-incarnation", authority_namespace, encoded)};
}

clock_identity :: (incarnation: Service_Incarnation) -> []u8 {
	return make_key("service-clock", incarnation.namespace);
}

issue_session :: (incarnation: *Service_Incarnation) -> bool, Session_Identities {
	ok, token := issue_token(*incarnation.session_counter);
	if !ok {
		return false, {};
	}


	identity_ok, identity := try_session_identity(context.allocator, incarnation.namespace, token);
	return identity_ok, {session = identity};
}

try_session_identity :: (allocator: Allocator, namespace: []u8, token: u64) -> (bool, Session_ID) {
	ok, key := try_token_identity(allocator, "session", namespace, token);
	return ok, xx key;
}

try_token_identity :: (allocator: Allocator, tag: string, parent: []u8, token: u64) -> (bool, []u8) {
	bytes: [8]u8;
	for 0..7 {
		bytes[it] = xx ((token >> (it * 8)) & 0xFF);
	}

	ok, key := try_output_key(allocator, tag, parent, bytes);
	return ok, key;
}

issue_world :: (identities: *Session_Identities) -> bool, World_ID {
	ok, token := issue_token(*identities.world_counter);
	if !ok {
		return false, [];
	}


	identity_ok, identity := try_token_identity(context.allocator, "world", xx identities.session, token);
	return identity_ok, xx identity;
}

issue_result :: (identities: *Session_Identities) -> bool, Result_ID {
	ok, token := issue_token(*identities.result_counter);
	if !ok {
		return false, [];
	}


	identity_ok, identity := try_token_identity(context.allocator, "result", xx identities.session, token);
	return identity_ok, xx identity;
}

issue_operation :: (identities: *Session_Identities) -> bool, Operation_ID {
	ok, token := issue_token(*identities.operation_counter);
	if !ok {
		return false, [];
	}


	identity_ok, identity := try_token_identity(context.allocator, "operation", xx identities.session, token);
	return identity_ok, xx identity;
}

register_handle :: (registry: *Handle_Registry, $kind: Handle_Kind) -> bool, Handle(kind) {
	if registry.free_slots.count {
		slot := registry.free_slots.head;
		entry := *registry.slots[slot];
		registry.free_slots.head = entry.next_free;
		registry.free_slots.count -= 1;
		entry.next_free = 0;
		entry.generation += 1;
		entry.kind = kind;
		entry.live = true;
		return true, {session = registry.session, slot = slot, generation = entry.generation, owner_service = registry.owner_service, owner_token = registry.owner_token};
	}


	if registry.slots.count == registry.slots.allocated {
		capacity := registry.slots.allocated;
		if capacity >= S64_MAX / size_of(Registration_Slot) {
			return false, {};
		}


		capacity += min(max(capacity, 4), S64_MAX / size_of(Registration_Slot) - capacity);
		allocator := ifx registry.slots.allocator.proc then registry.slots.allocator else context.allocator;
		ok, storage := try_output_array(allocator, capacity, Registration_Slot);
		if !ok {
			return false, {};
		}


		previous := registry.slots.data;
		if registry.slots.count {
			memcpy(storage.data, previous, registry.slots.count * size_of(Registration_Slot));
		}

		registry.slots.data = storage.data;
		registry.slots.allocated = storage.count;
		registry.slots.allocator = allocator;
		free(previous,, allocator);
	}

	array_add(*registry.slots, {generation = 1, kind = kind, live = true});
	return true, {session = registry.session, slot = xx (registry.slots.count - 1), generation = 1, owner_service = registry.owner_service, owner_token = registry.owner_token};
}

// Slot numbers are local and reusable.
// Check owner, session, kind, and generation so a stale handle cannot resolve to a different object merely because it occupies the same slot.
handle_is_live :: (registry: *Handle_Registry, handle: Handle($K)) -> bool {
	if handle.slot >= xx registry.slots.count {
		return false;
	}


	if registry.owner_service {
		if handle.owner_service != registry.owner_service || handle.owner_token != registry.owner_token {
			return false;
		}
	}

	if !bytes_equal(xx handle.session, xx registry.session) {
		return false;
	}


	entry := registry.slots[handle.slot];
	return entry.live && entry.kind == K && entry.generation == handle.generation;
}

release_handle :: (registry: *Handle_Registry, handle: Handle($K)) -> bool {
	if !handle_is_live(registry, handle) {
		return false;
	}


	entry := *registry.slots[handle.slot];
	entry.live = false;

	// Retire an exhausted slot rather than wrapping back to an already issued generation:
	if entry.generation == U64_MAX {
		entry.retired = true;
	} else {
		entry.next_free = registry.free_slots.head;
		registry.free_slots.head = handle.slot;
		registry.free_slots.count += 1;
	}

	return true;
}
