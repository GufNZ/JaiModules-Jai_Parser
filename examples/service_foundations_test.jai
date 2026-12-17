/*
The service depends on small contracts for equality, identity, limits, and epochs.
Testing them directly helps distinguish a broken invariant from a later failure in a worker, cache lookup, or client operation.

This suite checks canonical encodings and digests, generation and reservation behavior, and the durable epoch issuer.
Those checks establish the primitives the provider, coordinator, and store must agree on.
*/

// Phase-2 foundations tests: canonical encodings, content digest, identities/handles, limits/ledger and the epoch issuer.
// Run from this directory: jai service_foundations_test.jai -x64 -quiet && ./service_foundations_test.exe
#import "Basic";
#import "File";
#import "File_Utilities";
#import "Process";
#import "Sort";
#import "String";

Service :: #import "Jai_Parser/service"(TEST_HOOKS = true);
// Injects epoch allocation rejection and records callbacks to verify unlocked cleanup and retry.
Epoch_Allocation_Probe :: struct {
	delegate:		Allocator;
	lock_directory:	string;
	reject_at:		s64;
	attempts:		s64;
	live:			s64;
}

// Operators from a named import are not visible here, so alias the one the tests use.
operator == :: Service.operator ==;

main :: () {
	arguments := get_command_line_arguments();
	if arguments.count == 5 && arguments[1] == "--reserve-epochs" {
		reserve_epochs_child(arguments[2], arguments[3], string_to_int(arguments[4]));
		return;
	}


	test_key_encoding();
	test_value_encodings();
	test_canonical_allocation_denial();
	test_canonical_single_allocation();
	test_canonical_order();
	test_parse_key();
	test_digest();
	test_identities();
	test_handle_registry();
	test_limits();
	test_ledger();
	test_epoch_issuer(arguments[0]);
	print("Service foundations \e[92mPASS\e[0m.\n");
}

// Independent oracle: literal byte layout of K(tag, fields), not the production encoder.
literal_le64 :: (value: u64) -> [8]u8 {
	result: [8]u8;
	for 0..7 {
		result[it] = xx ((value >> (8 * it)) & 0xFF);
	}

	return result;
}

expected_key :: (tag: string, fields: .. string) -> []u8 {
	expected: [..]u8;
	add_all :: (expected: *[..]u8, bytes: []u8) {
		for bytes {
			array_add(expected, it);
		}
	}

	add_all(*expected, literal_le64(13));
	add_all(*expected, xx "jai-cache-key");
	add_all(*expected, u8.[1, 0, 0, 0]);
	add_all(*expected, literal_le64(xx tag.count));
	add_all(*expected, xx tag);
	add_all(*expected, literal_le64(xx fields.count));
	for fields {
		add_all(*expected, literal_le64(xx it.count));
		add_all(*expected, xx it);
	}

	return expected;
}

test_key_encoding :: () {
	assert(Service.bytes_equal(Service.make_key("t", xx "ab"), expected_key("t", "ab")));
	assert(Service.bytes_equal(Service.make_key("empty"), expected_key("empty")));
	assert(Service.bytes_equal(Service.make_key("pair", xx "", xx "x"), expected_key("pair", "", "x")));

	// Negative control: the oracle comparison must notice a one-byte difference.
	mutated := expected_key("t", "ab");
	mutated[mutated.count - 1] = "c";
	assert(!Service.bytes_equal(Service.make_key("t", xx "ab"), mutated));

	// Nested keys are framed fields, so field boundaries cannot be confused.
	assert(!Service.bytes_equal(Service.make_key("t", xx "ab", xx "c"), Service.make_key("t", xx "a", xx "bc")));
}

test_value_encodings :: () {
	assert(Service.bytes_equal(Service.v_bool(true), expected_key("bool", "\x01")));
	assert(Service.bytes_equal(Service.v_u16(0x1234), expected_key("u16", "\x34\x12")));
	assert(Service.bytes_equal(Service.v_s32(-2), expected_key("s32", "\xFE\xFF\xFF\xFF")));
	assert(Service.bytes_equal(Service.v_u64(1), expected_key("u64", "\x01\x00\x00\x00\x00\x00\x00\x00")));

	negative_zero := -0.0;
	assert(Service.bytes_equal(Service.v_float64_bits(negative_zero), expected_key("float64-bits", "\x00\x00\x00\x00\x00\x00\x00\x80")));
	assert(!Service.bytes_equal(Service.v_float64_bits(negative_zero), Service.v_float64_bits(0.0)));
	nan_bits: u64 = 0x7FF8_0000_0000_1234;
	nan := (*nan_bits).(*float64).*;
	assert(Service.bytes_equal(Service.v_float64_bits(nan), expected_key("float64-bits", "\x34\x12\x00\x00\x00\x00\xF8\x7F")));

	ascii_ok, ascii := Service.v_ascii("jai-cache-interface/1");
	assert(ascii_ok && Service.bytes_equal(ascii, expected_key("ascii", "jai-cache-interface/1")));
	for string.["", "has space", "tab\t", "\x7F", "caf\xC3\xA9"] {
		ok := Service.v_ascii(it);
		assert(!ok, "\e[91mASCII tag '%' should reject.\e[0m", it);
	}

	assert(Service.bytes_equal(Service.v_null(), expected_key("null")));
	assert(!Service.bytes_equal(Service.v_null(), Service.v_bytes([])));
	schema := "jai-cache-interface/1/Example".([]u8);
	record := Service.v_record(schema, Service.v_bool(false), Service.v_bytes(xx "x"));
	assert(Service.bytes_equal(record, Service.make_key("record", schema, Service.v_bool(false), Service.v_bytes(xx "x"))));
	assert(Service.bytes_equal(Service.v_enum(schema, "FIRST"), expected_key("enum", "jai-cache-interface/1/Example", "FIRST")));
	assert(Service.interface_schema("Example") == "jai-cache-interface/1/Example");
}

test_canonical_order :: () {
	assert(Service.compare_canonical(xx "ab", xx "ab") == 0);
	assert(Service.compare_canonical(xx "a", xx "ab") < 0);
	assert(Service.compare_canonical(xx "ab", xx "a") > 0);
	assert(Service.compare_canonical(xx "\x01", xx "\xFF") < 0);
	assert(Service.compare_canonical(xx "", xx "\x00") < 0);
}

test_parse_key :: () {
	key := Service.make_key("tag", xx "one", xx "", xx "three");
	ok, view := Service.parse_key(key, 8);
	assert(ok && Service.bytes_equal(view.tag, xx "tag") && view.fields.count == 3);
	assert(Service.bytes_equal(view.fields[0], xx "one") && !view.fields[1].count && Service.bytes_equal(view.fields[2], xx "three"));

	for prefix: 0..key.count - 1 {
		truncated_ok := Service.parse_key({count = prefix, data = key.data}, 8);
		assert(!truncated_ok, "\e[91mTruncated key of % bytes accepted.\e[0m", prefix);
	}

	trailing: [..]u8;
	array_add(*trailing, ..key);
	array_add(*trailing, 0);
	trailing_ok := Service.parse_key(trailing, 8);
	assert(!trailing_ok);

	too_many_ok := Service.parse_key(key, 2);
	assert(!too_many_ok);

	wrong_version := array_copy(key);
	wrong_version[8 + 13] = 2;
	version_ok := Service.parse_key(wrong_version, 8);
	assert(!version_ok);

	wrong_magic := array_copy(key);
	wrong_magic[8] = "J";
	magic_ok := Service.parse_key(wrong_magic, 8);
	assert(!magic_ok);

	// A huge declared field count must reject before any allocation proportional to it.
	huge := Service.make_key("tag");
	count_at := huge.count - 8;
	for 0..7 {
		huge[count_at + it] = 0xFF;
	}

	huge_ok := Service.parse_key(huge, Service.U64_MAX);
	assert(!huge_ok);
}

test_digest :: () {
	sizes :: s64.[0, 1, 15, 16, 31, 32, 255, 256, 257, 4095, 4096, 4097, 100_000];
	chunks :: s64.[1, 7, 64, 4096];
	data := NewArray(100_000, u8);
	for * data {
		it.* = xx ((it_index * 131 + 7) & 0xFF);
	}

	for size: sizes {
		input: []u8 = {count = size, data = data.data};
		one_shot := Service.digest_128(input);
		assert(one_shot == Service.digest_128(input), "\e[91mDigest is not deterministic for % bytes.\e[0m", size);
		for chunk: chunks {
			state: Service.Digest_State;
			Service.digest_begin(*state);
			offset := 0;
			while offset < size {
				length := min(chunk, size - offset);
				Service.digest_absorb(*state, {count = length, data = data.data + offset});
				offset += length;
			}

			assert(Service.digest_end(*state) == one_shot, "\e[91mStreaming digest differs for % bytes in % byte chunks.\e[0m", size, chunk);
		}

		if size {
			data[size / 2] ^= 0x01;
			assert(Service.digest_128(input) != one_shot, "\e[91mBit flip not detected for % bytes.\e[0m", size);
			data[size / 2] ^= 0x01;
		}
	}

	// Regression pins for this meow_hash build, not independent published vectors.
	empty := Service.digest_128([]);
	abc := Service.digest_128(xx "abc");
	assert(hex(empty) == "45C059582AA07C655E26830355B5A775", "\e[91mEmpty-input digest changed: %.\e[0m", hex(empty));
	assert(hex(abc) == "3BCC0A43EC73F719B49A4C426B236D5F", "\e[91m\"abc\" digest changed: %.\e[0m", hex(abc));
}

hex :: (digest: Service.Digest_128) -> string {
	builder: String_Builder;
	Service.append_uppercase_hex(*builder, digest.bytes);
	return builder_to_string(*builder,, temp);
}

reject_identity_allocation :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	assert(mode == .ALLOCATE);
	return null;
}

test_identities :: () {
	authority := "test-authority".([]u8);
	incarnation := Service.make_service_incarnation(authority, 7);
	assert(Service.bytes_equal(incarnation.namespace, expected_key("service-incarnation", "test-authority", "\x07\x00\x00\x00\x00\x00\x00\x00")));
	other := Service.make_service_incarnation(authority, 8);
	assert(!Service.bytes_equal(incarnation.namespace, other.namespace));

	ok_a, session_a := Service.issue_session(*incarnation);
	ok_b, session_b := Service.issue_session(*incarnation);
	assert(ok_a && ok_b && !Service.bytes_equal(xx session_a.session, xx session_b.session));
	{
		push_allocator({proc = reject_identity_allocation});
		world_ok, rejected := Service.issue_world(*session_a);
		assert(!world_ok && !rejected.count && session_a.world_counter.next == 2);
	}

	world_ok, world := Service.issue_world(*session_a);
	assert(world_ok && session_a.world_counter.next == 3);
	key := Service.make_key("world", session_a.session.([]u8), Service.little_endian(2, 8,, temp));
	assert(Service.bytes_equal(world.([]u8), key));
	free(key.data);
	{
		push_allocator({proc = reject_identity_allocation});
		result_ok, rejected := Service.issue_result(*session_a);
		assert(!result_ok && !rejected.count && session_a.result_counter.next == 2);
	}

	result_ok, result := Service.issue_result(*session_a);
	assert(result_ok && session_a.result_counter.next == 3);
	result_key := Service.make_key("result", session_a.session.([]u8), Service.little_endian(2, 8,, temp));
	assert(Service.bytes_equal(result.([]u8), result_key));
	free(result_key.data);
	assert(!Service.bytes_equal(xx world, xx result), "\e[91mEqual tokens in different domains must stay distinct.\e[0m");

	counter := Service.Identity_Counter.{next = Service.U64_MAX - 1};
	last_ok, last := Service.issue_token(*counter);
	exhausted_ok, _ := Service.issue_token(*counter);
	assert(last_ok && last == Service.U64_MAX - 1 && !exhausted_ok);
	still_exhausted, _ := Service.issue_token(*counter);
	assert(!still_exhausted);
}

reject_registry_allocation :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	assert(false, "Release and reuse must not call the allocator.");
	return null;
}

test_handle_registry :: () {
	registry: Service.Handle_Registry;
	registry.session = xx "session-a".([]u8);
	defer array_free(registry.slots);

	{
		push_allocator({proc = reject_identity_allocation});
		allocated, rejected := Service.register_handle(*registry, .WORLD);
		assert(!allocated && !rejected.generation && !registry.slots.count && !registry.slots.data);
	}

	ok, world := Service.register_handle(*registry, .WORLD);
	assert(ok && world.slot == 0 && world.generation == 1 && Service.handle_is_live(*registry, world));

	_, ticket := Service.register_handle(*registry, .TICKET);
	assert(ticket.slot == 1);

	forged := Service.Handle(.RESULT).{session = world.session, slot = world.slot, generation = world.generation};
	assert(!Service.handle_is_live(*registry, forged), "\e[91mA handle of the wrong kind must not validate.\e[0m");

	foreign := world;
	foreign.session = xx "session-b";
	assert(!Service.handle_is_live(*registry, foreign));

	{
		push_allocator({proc = reject_registry_allocation});
		assert(Service.release_handle(*registry, world));
	}
	assert(!Service.release_handle(*registry, world), "\e[91mDouble release must fail.\e[0m");
	assert(!Service.handle_is_live(*registry, world));

	_, reused := Service.register_handle(*registry, .RESULT);
	assert(reused.slot == world.slot && reused.generation == 2);
	stale := Service.Handle(.RESULT).{session = world.session, slot = world.slot, generation = world.generation};
	assert(!Service.handle_is_live(*registry, stale), "\e[91mA stale generation must not address the reused slot.\e[0m");

	registry.slots[reused.slot].generation = Service.U64_MAX;
	reused.generation = Service.U64_MAX;
	assert(Service.release_handle(*registry, reused));
	assert(registry.slots[reused.slot].retired && !registry.free_slots.count);
	_, fresh := Service.register_handle(*registry, .WAITER);
	assert(fresh.slot == 2 && fresh.generation == 1, "\e[91mAn exhausted slot must be retired, never reused.\e[0m");

	{
		push_allocator({proc = reject_registry_allocation});
		assert(Service.release_handle(*registry, ticket));
		assert(Service.release_handle(*registry, fresh));
		assert(registry.free_slots.count == 2);
		first_ok, first := Service.register_handle(*registry, .WORLD);
		second_ok, second := Service.register_handle(*registry, .RESULT);
		assert(first_ok && first.slot == fresh.slot && first.generation == fresh.generation + 1);
		assert(second_ok && second.slot == ticket.slot && second.generation == ticket.generation + 1);
		assert(!registry.free_slots.count && registry.slots.count == 3);
	}

	while registry.slots.count < registry.slots.allocated {
		assert(Service.register_handle(*registry, .TICKET));
	}

	before := registry.slots;
	registry.slots.allocator = {proc = reject_identity_allocation};
	allocated, rejected := Service.register_handle(*registry, .RESULT);
	registry.slots.allocator = before.allocator;
	assert(!allocated && !rejected.generation && !registry.free_slots.count);
	assert(registry.slots.data == before.data && registry.slots.count == before.count && registry.slots.allocated == before.allocated);
	assert(registry.slots[world.slot].retired && registry.slots[world.slot].generation == Service.U64_MAX);
	assert(registry.slots[ticket.slot].live && registry.slots[ticket.slot].generation == ticket.generation + 1);
	retry_ok, retried := Service.register_handle(*registry, .RESULT);
	assert(retry_ok && retried.slot == xx before.count && retried.generation == 1);
}

test_limits :: () {
	assert(Service.budget_admission(-1, 100, 25, 75, false, true, false) == .FITS);
	assert(Service.budget_admission(40, 100, 25, 15, false, true, false) == .FITS);
	assert(Service.budget_admission(40, 100, 25, 16, true, true, false) == .EVICT);
	assert(Service.budget_admission(40, 100, 25, 16, false, true, false) == .OVERSIZED);
	assert(Service.budget_admission(40, 100, 41, 1, false, true, true) == .REJECTED);
	assert(Service.budget_admission(40, 100, 41, 1, true, true, true) == .EVICT);
	assert(Service.budget_admission(40, 100, 25, 16, false, false, false) == .REJECTED);
	assert(Service.budget_admission(0, 100, 0, 1, true, true, false) == .REJECTED);
	assert(Service.budget_admission(40, 100, 25, 76, false, true, false) == .REJECTED);
	assert(Service.budget_admission(40, 100, 25, 76, true, true, false) == .EVICT);
	assert(Service.budget_admission(40, 100, 0, 101, true, true, false) == .REJECTED);
	assert(Service.budget_admission(40, 100, 101, 1, true, true, false) == .REJECTED);
	assert(Service.budget_admission(-2, 100, 0, 0, true, true, false) == .REJECTED);
	assert(Service.budget_admission(40, 100, 0, 41, true, true, false) == .OVERSIZED);

	ceilings: Service.Limits;
	minima: Service.Limits;
	for * ceilings.values {
		it.* = 1000;
	}

	minima.values[Service.Limit_Name.LIVE_HANDLES] = 2;

	failure, defaults := Service.negotiate_limits({}, ceilings, minima);
	assert(failure == .NONE && defaults.values[Service.Limit_Name.OWNED_BYTES] == 1000);

	request: Service.Limit_Request;
	request.values[Service.Limit_Name.OWNED_BYTES] = 400;
	request.values[Service.Limit_Name.VALUE_BYTES] = 5000;
	request.values[Service.Limit_Name.BATCH_EVENTS] = 0;
	effective_failure, effective := Service.negotiate_limits(request, ceilings, minima);
	assert(effective_failure == .NONE);
	assert(effective.values[Service.Limit_Name.OWNED_BYTES] == 400);
	assert(effective.values[Service.Limit_Name.VALUE_BYTES] == 1000, "\e[91mA request above the ceiling is clamped to it.\e[0m");
	assert(effective.values[Service.Limit_Name.BATCH_EVENTS] == 0);

	below_minimum: Service.Limit_Request;
	below_minimum.values[Service.Limit_Name.LIVE_HANDLES] = 1;
	minimum_failure, _, minimum_name := Service.negotiate_limits(below_minimum, ceilings, minima);
	assert(minimum_failure == .LIMIT && minimum_name == .LIVE_HANDLES);

	invalid: Service.Limit_Request;
	invalid.values[Service.Limit_Name.KEY_BYTES] = -2;
	invalid_failure, _, invalid_name := Service.negotiate_limits(invalid, ceilings, minima);
	assert(invalid_failure == .INVALID_ARGUMENT && invalid_name == .KEY_BYTES);

	assert(Service.within_limit(effective, .OWNED_BYTES, 400) && !Service.within_limit(effective, .OWNED_BYTES, 401));
	assert(!Service.within_limit(effective, .OWNED_BYTES, -1));
}

test_ledger :: () {
	ledger: Service.Resource_Ledger;
	ledger.limits.values[Service.Limit_Name.LIVE_HANDLES] = 4;
	ledger.limits.values[Service.Limit_Name.OWNED_BYTES] = 100;

	assert(Service.reserve(*ledger, {.LIVE_HANDLES, 2}, {.OWNED_BYTES, 60}));
	assert(!Service.reserve(*ledger, {.LIVE_HANDLES, 1}, {.OWNED_BYTES, 41}), "\e[91mOne over the byte limit must reject.\e[0m");
	assert(ledger.reserved[Service.Limit_Name.LIVE_HANDLES] == 2, "\e[91mA rejected reservation must not leave partial charges.\e[0m");
	assert(Service.reserve(*ledger, {.LIVE_HANDLES, 1}, {.OWNED_BYTES, 40}), "\e[91mExactly reaching the limit is allowed.\e[0m");

	Service.commit_reserved(*ledger, .LIVE_HANDLES, 3);
	assert(ledger.live[Service.Limit_Name.LIVE_HANDLES] == 3 && !ledger.reserved[Service.Limit_Name.LIVE_HANDLES]);
	assert(!Service.reserve(*ledger, {.LIVE_HANDLES, 2}));
	Service.release_live(*ledger, .LIVE_HANDLES, 1);
	assert(Service.reserve(*ledger, {.LIVE_HANDLES, 2}));

	assert(!Service.reserve(*ledger, {.OWNED_BYTES, -1}));
	assert(!Service.reserve(*ledger, {.OWNED_BYTES, Service.S64_MAX}, {.OWNED_BYTES, 1}), "\e[91mAmount overflow must reject.\e[0m");
	Service.release_reserved(*ledger, .OWNED_BYTES, 100);
	assert(!ledger.reserved[Service.Limit_Name.OWNED_BYTES]);
}

test_canonical_allocation_denial :: () {
	field := ([]u8).{data = "field".data, count = 5};
	push_allocator(Allocator.{proc = reject_identity_allocation});
	assert(!Service.make_key("test", field).count);
	assert(!Service.little_endian(0xFEDCBA9876543210, 8).count);
	assert(!Service.interface_schema("Test").count);
	ascii_ok, ascii := Service.v_ascii("test");
	assert(!ascii_ok && !ascii.count);
	assert(!Service.v_bytes(field).count && !Service.v_bool(true).count);
	assert(!Service.v_u8(0xFE).count && !Service.v_u16(0xFEDC).count && !Service.v_u32(0xFEDCBA98).count);
	assert(!Service.v_u64(0xFEDCBA9876543210).count && !Service.v_s32(-23).count && !Service.v_s64(-23).count);
	assert(!Service.v_float64_bits(-1.5).count && !Service.v_enum(field, "test").count && !Service.v_null().count);
	assert(!Service.v_record(field, field).count && !Service.v_variant(field, "test", field).count);
	assert(!Service.v_sequence(field, field).count);
	assert(!Service.document_id(field, 0xFEDCBA98, field).count && !Service.source_revision_of(field).count);
	assert(!Service.provider_frontier_id(field, xx field, 0xFEDCBA9876543210).count);
	assert(!Service.provider_revision_id(field, xx field, field, field).count);
	assert(!Service.make_service_incarnation(field, 0xFEDCBA9876543210).namespace.count);
	assert(!Service.clock_identity({namespace = field}).count && !Service.context_id(field).count);
	assert(!Service.encode_epoch_file(field, 23).count);
}

probe_epoch_allocation :: (mode: Allocator_Mode, size: s64, old_size: s64, memory: *void, data: *void) -> *void {
	probe := data.(*Epoch_Allocation_Probe);
	if probe.lock_directory.count && (mode == .ALLOCATE || mode == .FREE && memory) {
		locked, lock := Service.hold_epoch_lock(probe.lock_directory);
		assert(locked, "Allocator callback ran under the epoch lock.");
		Service.drop_epoch_lock(lock);
	}

	if mode == .ALLOCATE {
		probe.attempts += 1;
		if probe.attempts == probe.reject_at {
			return null;
		}
	}

	result := probe.delegate.proc(mode, size, old_size, memory, probe.delegate.data);
	if mode == .ALLOCATE && result {
		probe.live += 1;
	} else if mode == .FREE && memory {
		probe.live -= 1;
	}
	return result;
}

test_epoch_allocation_failures :: (directory: string, epoch_path: string, authority: []u8) {
	STAGING_BASELINE :: "previous unfinished write";
	POSITIONS :: #ifx OS == .WINDOWS then 6 else 7;

	staging_path := tprint("%.staging", epoch_path);
	assert(write_entire_file(staging_path, STAGING_BASELINE));
	baseline := Service.encode_epoch_file(authority, 13);
	defer free(baseline.data);
	for reject_at: 1..POSITIONS {
		probe := Epoch_Allocation_Probe.{
			delegate = context.allocator,
			lock_directory = directory,
			reject_at = reject_at,
		};
		allocator := Allocator.{proc = probe_epoch_allocation, data = *probe};
		ok, epoch, failure := Service.reserve_epoch(directory, authority,, allocator);
		assert(!ok && !epoch && failure == .RESOURCE_EXHAUSTED);
		assert(probe.attempts == reject_at && !probe.live);
		text, read_ok := read_entire_file(epoch_path,, temp);
		assert(read_ok && text == baseline);
		staging, staging_ok := read_entire_file(staging_path,, temp);
		assert(staging_ok && staging == STAGING_BASELINE);
	}

	probe := Epoch_Allocation_Probe.{delegate = context.allocator, lock_directory = directory};
	allocator := Allocator.{proc = probe_epoch_allocation, data = *probe};
	ok, epoch := Service.reserve_epoch(directory, authority,, allocator);
	assert(ok && epoch == 14 && probe.attempts == POSITIONS && !probe.live);
	assert(!file_exists(staging_path));
	print("Epoch allocation rejection, unchanged files, unlocked callbacks and retry \e[92mPASS\e[0m\n");
}

test_canonical_single_allocation :: () {
	number := expected_key("u64", "\x10\x32\x54\x76\x98\xBA\xDC\xFE");
	variant := expected_key("variant", "schema", "FIELD", "name");
	document := expected_key("document", "provider", "\x98\xBA\xDC\xFE", "file");
	probe := Epoch_Allocation_Probe.{delegate = context.allocator};
	push_allocator(Allocator.{proc = probe_epoch_allocation, data = *probe});
	actual_number := Service.v_u64(0xFEDCBA9876543210);
	assert(Service.bytes_equal(actual_number, number) && probe.attempts == 1);
	free(actual_number.data);
	actual_variant := Service.v_variant(xx "schema", "FIELD", xx "name");
	assert(Service.bytes_equal(actual_variant, variant) && probe.attempts == 2);
	free(actual_variant.data);
	actual_document := Service.document_id(xx "provider", 0xFEDCBA98, xx "file");
	assert(Service.bytes_equal(actual_document, document) && probe.attempts == 3);
	free(actual_document.data);
	assert(!probe.live);
}

test_epoch_issuer :: (executable: string) {
	NAMESPACE_HEX :: "70726F6A6563743A443A2F6578616D706C65";
	PROCESSES :: 4;
	PER_PROCESS :: 25;

	directory := tprint("%/.build/epoch_test", #filepath);
	make_directory_if_it_does_not_exist(directory, recursive = true);
	epoch_path := tprint("%/%", directory, Service.EPOCH_FILE_NAME);
	file_delete(epoch_path);
	authority := "project:D:/example".([]u8);

	ok, first := Service.reserve_epoch(directory, authority);
	assert(ok && first == 1);
	ok_second, second := Service.reserve_epoch(directory, authority);
	assert(ok_second && second == 2);
	ok_floor, floored := Service.reserve_epoch(directory, authority, 10);
	assert(ok_floor && floored == 11);

	// A deleted epoch file restarts above the head floor, never at 1.
	file_delete(epoch_path);
	ok_deleted, after_delete := Service.reserve_epoch(directory, authority, 11);
	assert(ok_deleted && after_delete == 12);

	ok_other, _, other_failure := Service.reserve_epoch(directory, xx "project:D:/other");
	assert(!ok_other && other_failure == .AUTHORITY_MISMATCH);
	ok_after_mismatch, after_mismatch := Service.reserve_epoch(directory, authority);
	assert(ok_after_mismatch && after_mismatch == 13, "\e[91mA rejected reservation must not consume or reset the epoch.\e[0m");
	test_epoch_allocation_failures(directory, epoch_path, authority);

	assert(write_entire_file(epoch_path, tprint("jai-cache-epoch/1\n%\n8\n", NAMESPACE_HEX)));
	rollback_ok, after_rollback := Service.reserve_epoch(directory, authority, 14);
	assert(rollback_ok && after_rollback == 15);
	assert(write_entire_file(epoch_path, tprint("jai-cache-epoch/1\n%\n17\n", NAMESPACE_HEX)));
	fork_ok, after_fork := Service.reserve_epoch(directory, authority, 15);
	assert(fork_ok && after_fork == 18);
	contents, fork_record_ok := read_entire_file(epoch_path,, temp);
	assert(fork_record_ok && contents == tprint("jai-cache-epoch/1\n%\n18\n", NAMESPACE_HEX));

	malformed_files := string.[
		"",
		"jai-cache-epoch/1\n",
		"wrong/1\nAB\n1\n",
		tprint("jai-cache-epoch/1\r\n%\n1\n", NAMESPACE_HEX),
		tprint("jai-cache-epoch/1\n%\n01\n", NAMESPACE_HEX),
		tprint("jai-cache-epoch/1\n%\n99999999999999999999\n", NAMESPACE_HEX),
		tprint("jai-cache-epoch/1\n%\n5", NAMESPACE_HEX),
		tprint("jai-cache-epoch/1\n%\n5\nextra\n", NAMESPACE_HEX)
	];
	assert(Service.encode_epoch_file(authority, 5,, temp) == tprint("jai-cache-epoch/1\n%\n5\n", NAMESPACE_HEX));
	for malformed_files {
		write_entire_file(epoch_path, it);
		ok_malformed, _, malformed_failure := Service.reserve_epoch(directory, authority);
		assert(!ok_malformed && malformed_failure == .MALFORMED_FILE, "\e[91mMalformed epoch file % accepted (%).\e[0m", it_index, malformed_failure);
	}

	write_entire_file(epoch_path, Service.encode_epoch_file(authority, Service.U64_MAX - 1,, temp));
	ok_exhausted, _, exhausted_failure := Service.reserve_epoch(directory, authority);
	assert(!ok_exhausted && exhausted_failure == .EXHAUSTED);

	// One lock attempt makes a lock left held by a failure path fail fast instead of waiting.
	hooks := *Service.epoch_test_hooks;
	hooks.lock_attempts = 1;

	// Injected I/O failures reserve nothing, leave the epoch file intact and release the lock.
	intact := Service.encode_epoch_file(authority, 20);
	write_entire_file(epoch_path, intact);
	for Service.Epoch_Fault_Point.[.READ, .STAGING_WRITE, .REPLACE] {
		hooks.fail_at = it;
		ok_fault, _, fault_failure := Service.reserve_epoch(directory, authority);
		hooks.fail_at = .NONE;
		assert(!ok_fault && fault_failure == .IO_ERROR, "\e[91mFault % gave %.\e[0m", it, fault_failure);
		contents, read_ok := read_entire_file(epoch_path);
		assert(read_ok && contents == intact, "\e[91mFault % changed the epoch file.\e[0m", it);
	}

	ok_recovered, recovered := Service.reserve_epoch(directory, authority);
	assert(ok_recovered && recovered == 21, "\e[91mA failed reservation consumed an epoch or left the lock held.\e[0m");

	// A held lock blocks reservation; without the lock's exclusion the same holder does not (negative control).
	held_ok, held := Service.hold_epoch_lock(directory);
	assert(held_ok);
	ok_blocked, _, blocked_failure := Service.reserve_epoch(directory, authority);
	assert(!ok_blocked && blocked_failure == .LOCK_UNAVAILABLE, "\e[91mA reservation ran while the lock was held (%).\e[0m", blocked_failure);
	hooks.shared_lock = true;
	ok_shared := Service.reserve_epoch(directory, authority);
	hooks.shared_lock = false;
	assert(ok_shared, "\e[91mControl undetected: a reservation without exclusion was still blocked.\e[0m");
	Service.drop_epoch_lock(held);
	hooks.lock_attempts = Service.EPOCH_LOCK_ATTEMPTS;

	// Concurrent processes must never receive the same epoch.
	file_delete(epoch_path);
	processes: [PROCESSES]Process;
	for * processes {
		started := create_process(it, executable, "--reserve-epochs", directory, "project:D:/example", tprint("%", PER_PROCESS), capture_and_return_output = true);
		assert(started);
	}

	seen: [..]u64;
	for * processes {
		defer deinit(it);

		finished, result := get_process_result(it, 30_000);
		assert(finished && result.type == .EXITED && result.exit_code == 0, "\e[91mEpoch child failed or timed out.\e[0m");
		output: [..]u8;
		buffer: [4096]u8;
		error_buffer: [4096]u8;
		capture_started := current_time_monotonic();
		while !it.output.eof || !it.error.eof {
			assert(to_milliseconds(current_time_monotonic() - capture_started) < 30_000, "\e[91mEpoch child output capture timed out.\e[0m");
			read_ok, output_bytes, error_bytes := read_from_process(it, buffer, error_buffer, 100);
			assert(read_ok, "\e[91mCould not read epoch child output.\e[0m");
			assert(!error_bytes, "\e[91mUnexpected epoch child stderr: %\e[0m", string.{count = error_bytes, data = error_buffer.data});
			for 0..output_bytes - 1 {
				array_add(*output, buffer[it]);
			}
		}

		for line: split(cast(string) output, "\n") {
			if line.count {
				value, value_ok := string_to_int(line, T = u64);
				assert(value_ok);
				array_add(*seen, value);
			}
		}
	}

	assert(seen.count == PROCESSES * PER_PROCESS, "\e[91mExpected % epochs, got %.\e[0m", PROCESSES * PER_PROCESS, seen.count);
	quick_sort(seen, x => x);
	for seen {
		assert(it == xx (it_index + 1), "\e[91mEpochs must be unique and contiguous: position % holds %.\e[0m", it_index, it);
	}
}

reserve_epochs_child :: (directory: string, authority: string, count: s64) {
	for 1..count {
		ok, epoch, failure := Service.reserve_epoch(directory, xx authority);
		if !ok {
			print("FAILED %\n", failure);
			exit(1);
		}


		print("%\n", epoch);
	}
}
