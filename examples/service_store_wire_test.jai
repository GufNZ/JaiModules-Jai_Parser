#import "Basic";
#import "String";
Service :: #import "Jai_Parser/service";
operator == :: Service.operator ==;

fixture_slice :: (text: string, count: s64) -> string {
	return .{data = text.data, count = count};
}

seal_fixture :: (prefix: string) -> string {
	digest := Service.digest_128(xx prefix);
	digits :: "0123456789ABCDEF";
	hex: [32]u8;
	for digest.bytes {
		hex[2 * it_index] = digits[it / 16];
		hex[2 * it_index + 1] = digits[it % 16];
	}

	return tprint("%HASH %\n", prefix, hex.(string));
}

main :: () {
	prefix :: "[1]\nJAI_CACHE_TEXT\nKIND SOURCE\nSCHEMA jai-cache-store-source/1\nBODY\nU 0\nEND\n";
	input := seal_fixture(prefix);
	ok, frame := Service.store_wire_preflight(input, .SOURCE);
	assert(ok && frame.rows == 1 && frame.body == "U 0\n" && frame.blob_key == Service.digest_128(xx input));
	assert(!Service.store_wire_preflight(input, .HEAD));
	assert(!Service.store_wire_preflight(input, .SOURCE, .{file_bytes = input.count.(u64) - 1}));
	assert(!Service.store_wire_preflight(input, .SOURCE, .{records = 0}));
	for 0..input.count - 1 {
		assert(!Service.store_wire_preflight(fixture_slice(input, it), .SOURCE));
	}

	bad := copy_string(input,, temp);
	bad[bad.count - 2] = xx (ifx bad[bad.count - 2] == #char "0" then #char "1" else #char "0");
	assert(!Service.store_wire_preflight(bad, .SOURCE));
	assert(!Service.store_wire_preflight(tprint("%\n", input), .SOURCE));
	for string.["U  0", "U 0 ", " U 0", "U\t0", "U 0\r", "# comment", ""] {
		invalid := seal_fixture(tprint("[1]\nJAI_CACHE_TEXT\nKIND SOURCE\nSCHEMA jai-cache-store-source/1\nBODY\n%\nEND\n", it));
		assert(!Service.store_wire_preflight(invalid, .SOURCE));
	}

	test_body();
	test_nested_body();
	test_wire_depth();
	test_wire_catalogue();
	print("Store wire PASS.\n");
}

source_fixture :: (body: string) -> string {
	return seal_fixture(tprint("[1]\nJAI_CACHE_TEXT\nKIND SOURCE\nSCHEMA jai-cache-store-source/1\nBODY\n%END\n", body));
}

Wire_Allocation_Probe :: struct {
	delegate: Allocator;
	reject_at: s64;
	attempts: s64;
	live: s64;
}

wire_probe :: (mode: Allocator_Mode, size: s64, old_size: s64, memory: *void, data: *void) -> *void {
	probe := data.(*Wire_Allocation_Probe);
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

test_body :: () {
	key := Service.Store_Wire_Schema.{type = .KEY};
	bytes := Service.Store_Wire_Schema.{type = .BYTES};
	fields := Service.Store_Wire_Field.[.{"source_revision", *key}, .{"source_bytes", *bytes}];
	schema := Service.Store_Wire_Schema.{type = .RECORD, fields = fields};
	body :: "R 2\nF source_revision\nB 1 1\nH 00\nF source_bytes\nB 2 1\nH FF0A\n";
	input := source_fixture(body);
	ok, decoded := Service.decode_store_wire(input, .SOURCE, *schema);
	assert(ok && decoded.values.count == 3);
	defer Service.free_store_wire_decoded(*decoded);

	assert(Service.bytes_equal(decoded.values[1].bytes, xx "\x00"));
	assert(Service.bytes_equal(decoded.values[2].bytes, xx "\xFF\n"));
	encoded_ok, encoded, blob := Service.encode_store_wire(.SOURCE, *schema, decoded.values);
	assert(encoded_ok && encoded == input && blob == decoded.blob_key);
	free(encoded.data);
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, .{key_bytes = 0}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, .{depth = 1}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, .{decoded_bytes = 2}));
	decoded_bytes := (3 * size_of(Service.Store_Wire_Value) + 3).(u64);
	limits := Service.Store_Wire_Limits.{
		file_bytes = input.count.(u64),
		line_bytes = 37,
		value_bytes = 2,
		key_bytes = 1,
		records = 7,
		elements = 2,
		depth = 2,
		decoded_bytes = decoded_bytes,
		transaction_bytes = input.count.(u64) + decoded_bytes,
	};
	probe := Wire_Allocation_Probe.{delegate = context.allocator};
	allocator := Allocator.{proc = wire_probe, data = *probe};
	exact_ok, exact := Service.decode_store_wire(input, .SOURCE, *schema, limits, allocator);
	assert(exact_ok && probe.attempts == 2 && probe.live == 2);
	Service.free_store_wire_decoded(*exact);
	assert(!probe.live);
	write_ok, exact_text := Service.encode_store_wire(.SOURCE, *schema, decoded.values, limits, allocator);
	assert(write_ok && exact_text == input && probe.attempts == 3 && probe.live == 1);
	free(exact_text.data,, allocator);
	assert(!probe.live);
	limits.transaction_bytes -= 1;
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, limits, allocator));
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values, limits, allocator));
	assert(probe.attempts == 3 && !probe.live);
	limits.transaction_bytes += 1;
	for reject_at: 1..2 {
		probe.attempts = 0;
		probe.reject_at = reject_at;
		assert(!Service.decode_store_wire(input, .SOURCE, *schema, limits, allocator));
		assert(probe.attempts == reject_at && !probe.live);
	}

	probe.attempts = 0;
	probe.reject_at = 1;
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values, limits, allocator));
	assert(probe.attempts == 1 && !probe.live);
	probe.attempts = 0;
	for string.["R 02\n", "R 2\nF source_bytes\nB 0 0\n", "R 2\nF source_revision\nB 1 1\nH ff\n", "R 2\nF source_revision\nB 64 2\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *schema, allocator = allocator));
	}

	assert(!probe.attempts && !probe.live);
}

test_nested_body :: () {
	unsigned := Service.Store_Wire_Schema.{type = .UNSIGNED};
	signed := Service.Store_Wire_Schema.{type = .SIGNED};
	boolean := Service.Store_Wire_Schema.{type = .BOOLEAN, nullable = true};
	float32_schema := Service.Store_Wire_Schema.{type = .FLOAT32};
	float64_schema := Service.Store_Wire_Schema.{type = .FLOAT64};
	bytes := Service.Store_Wire_Schema.{type = .BYTES};
	tags := string.["FIRST", "SECOND"];
	enum_schema := Service.Store_Wire_Schema.{type = .ENUM, tags = tags};
	array_schema := Service.Store_Wire_Schema.{type = .ARRAY, element = *boolean};
	fields := Service.Store_Wire_Field.[
		.{"unsigned", *unsigned},
		.{"signed", *signed},
		.{"choices", *array_schema},
		.{"enum_tag", *enum_schema},
		.{"float32_bits", *float32_schema},
		.{"float64_bits", *float64_schema},
		.{"bytes", *bytes},
	];
	arms := Service.Store_Wire_Arm.[.{"EMPTY", .[]}, .{"DATA", fields}];
	schema := Service.Store_Wire_Schema.{type = .VARIANT, arms = arms};
	chunk :: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F";
	rows := tprint(
		"%F enum_tag\nE SECOND\nF float32_bits\nX 0h80000000\nF float64_bits\nX 0h7FF8000000001234\nF bytes\nB 65 2\nH %\nH FF\n",
		"V DATA 7\nF unsigned\nU 18446744073709551615\nF signed\nS -9223372036854775808\nF choices\nA 3\nT 0\nN\nT 1\n",
		chunk
	);
	input := source_fixture(rows);
	ok, decoded := Service.decode_store_wire(input, .SOURCE, *schema);
	assert(ok && decoded.values.count == 11);
	defer Service.free_store_wire_decoded(*decoded);

	assert(decoded.values[0].number == 1 && decoded.values[1].number == Service.U64_MAX);
	assert(decoded.values[2].number == 0x8000000000000000 && decoded.values[3].number == 3);
	assert(decoded.values[4].type == .BOOLEAN && !decoded.values[4].number && decoded.values[5].type == .NULL);
	assert(decoded.values[6].number == 1 && decoded.values[7].number == 1);
	assert(decoded.values[8].number == 0x80000000 && decoded.values[9].number == 0x7FF8000000001234);
	assert(decoded.values[10].bytes.count == 65 && decoded.values[10].bytes[64] == 255);
	for 0..63 {
		assert(decoded.values[10].bytes[it] == it.(u8));
	}

	encoded_ok, encoded := Service.encode_store_wire(.SOURCE, *schema, decoded.values);
	assert(encoded_ok && encoded == input);
	free(encoded.data);
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, .{line_bytes = 129}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, .{value_bytes = 64}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, .{elements = 6}));
	assert(!Service.decode_store_wire(source_fixture("V MISSING 0\n"), .SOURCE, *schema));
	assert(!Service.decode_store_wire(source_fixture("V EMPTY 0\nF inactive\nU 0\n"), .SOURCE, *schema));
	for string.["U +1\n", "U 01\n", "U 18446744073709551616\n", "N\n", "U 0\nU 0\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *unsigned));
	}
	for string.["S -0\n", "S -01\n", "S +1\n", "S 9223372036854775808\n", "S -9223372036854775809\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *signed));
	}
	for string.["X 0hff800000\n", "X 0h0000000000000000\n", "X 1.0\n", "U 0\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *float32_schema));
	}
	for string.["B 0 1\nH 00\n", "B 1 1\nH F\n", "B 1 1\nH FF00\n", "B 65 2\nH FF\nH FF\n", "B 0 0\nH 00\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *bytes));
	}
	assert(!Service.decode_store_wire(source_fixture("E THIRD\n"), .SOURCE, *enum_schema));
	assert(!Service.decode_store_wire(source_fixture("T 2\n"), .SOURCE, *boolean));
	assert(!Service.decode_store_wire(source_fixture("A 18446744073709551615\nT 0\n"), .SOURCE, *array_schema));
	assert(!Service.encode_store_wire(.SOURCE, *schema, .{data = decoded.values.data, count = 10}));
	decoded.values[4].number = 2;
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values));
}

test_wire_depth :: () {
	schema := Service.Store_Wire_Schema.{type = .ARRAY};
	schema.element = *schema;
	rows := "A 0\n";
	for 1..Service.STORE_WIRE_DEPTH_MAX - 1 {
		rows = tprint("A 1\n%", rows);
	}

	input := source_fixture(rows);
	ok, decoded := Service.decode_store_wire(input, .SOURCE, *schema);
	assert(ok && decoded.values.count == Service.STORE_WIRE_DEPTH_MAX);
	defer Service.free_store_wire_decoded(*decoded);

	assert(!Service.decode_store_wire(source_fixture(tprint("A 1\n%", rows)), .SOURCE, *schema));
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values, .{depth = Service.STORE_WIRE_DEPTH_MAX - 1}));
}

test_wire_catalogue :: () {
	kinds := Service.Store_Wire_Kind.[.DESCRIPTOR, .SOURCE, .CONTEXT, .RECOVERY, .DOCUMENT, .MANIFEST, .HEAD];
	names := string.["DESCRIPTOR", "SOURCE", "CONTEXT", "RECOVERY", "DOCUMENT", "MANIFEST", "HEAD"];
	schemas := string.["descriptor", "source", "context", "recovery", "document", "manifest", "head"];
	for kinds {
		kind := it;
		name := names[it_index];
		schema := schemas[it_index];
		prefix := tprint("[1]\nJAI_CACHE_TEXT\nKIND %\nSCHEMA jai-cache-store-%/1\nBODY\nR 0\nEND\n", name, schema);
		input := seal_fixture(prefix);
		assert(Service.store_wire_preflight(input, kind));
		wrong_schema := seal_fixture(tprint("[1]\nJAI_CACHE_TEXT\nKIND %\nSCHEMA jai-cache-store-%/2\nBODY\nR 0\nEND\n", name, schema));
		assert(!Service.store_wire_preflight(wrong_schema, kind));
		manifest := kind == .DESCRIPTOR || kind == .MANIFEST || kind == .HEAD;
		within_manifest_limit := Service.store_wire_preflight(input, kind, .{manifest_bytes = 0});
		assert(within_manifest_limit == !manifest);
	}
}
