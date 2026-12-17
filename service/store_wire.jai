/*
Readers must reject a wrong kind or an oversized frame before making assumptions about its body.
The envelope puts those cheap checks ahead of schema traversal and allocation from potentially stale or damaged files.

This file defines store kinds and common wire limits, and preflights frames for the body codec.
It establishes whether deeper decoding is admissible, not whether the resulting record is authorized for a particular store or session.
*/

// Tags persisted frames so readers can reject a record of the wrong kind before decoding its body.
Store_Wire_Kind :: enum {
	DESCRIPTOR;	// Store format, policy and namespace binding.
	SOURCE;		// Exact source bytes and their encoding metadata.
	CONTEXT;	// Syntax context for reparsing captured source.
	RECOVERY;	// Recovery overlay and its continuity evidence.
	DOCUMENT;	// Per-document references to source and recovery slots.
	MANIFEST;	// The document set and references in one committed generation.
	HEAD;		// The authoritative published generation reference.
}

STORE_WIRE_MAX :u64: 0x7FFF_FFFF_FFFF_FFFF;

// Bounds work and storage while processing untrusted persisted frames.
Store_Wire_Limits :: struct {
	file_bytes:			u64 = STORE_WIRE_MAX;
	manifest_bytes:		u64 = STORE_WIRE_MAX;
	line_bytes:			u64 = STORE_WIRE_MAX;
	value_bytes:		u64 = STORE_WIRE_MAX;
	key_bytes:			u64 = STORE_WIRE_MAX;
	records:			u64 = STORE_WIRE_MAX;
	elements:			u64 = STORE_WIRE_MAX;
	depth:				u64 = STORE_WIRE_MAX;
	decoded_bytes:		u64 = STORE_WIRE_MAX;
	transaction_bytes:	u64 = STORE_WIRE_MAX;
}

// Represents the validated outer envelope independently of the schema used for the payload.
Store_Wire_Frame :: struct {
	body:		string;
	rows:		s64;
	blob_key:	Digest_128;
}

store_wire_preflight :: (input: string, kind: Store_Wire_Kind, limits: Store_Wire_Limits = {}) -> bool, Store_Wire_Frame {
	kind_name, schema := store_wire_names(kind);
	if !kind_name.count || input.count <= 0 || input.count.(u64) > min(limits.file_bytes, limits.transaction_bytes) {
		return false, {};
	}


	if (kind == .DESCRIPTOR || kind == .HEAD || kind == .MANIFEST) && input.count.(u64) > limits.manifest_bytes {
		return false, {};
	}


	remaining := input;
	if (
		store_wire_line(*remaining, limits.line_bytes) != "[1]"
		|| store_wire_line(*remaining, limits.line_bytes) != "JAI_CACHE_TEXT"
		|| !store_wire_prefixed(store_wire_line(*remaining, limits.line_bytes), "KIND ", kind_name)
		|| !store_wire_prefixed(store_wire_line(*remaining, limits.line_bytes), "SCHEMA ", schema)
		|| store_wire_line(*remaining, limits.line_bytes) != "BODY"
	) {
		return false, {};
	}


	body_start := remaining.data;
	rows: s64;
	while true {
		line_start := remaining.data;
		line := store_wire_line(*remaining, limits.line_bytes);
		if !line.count {
			return false, {};
		}


		if line == "END" {
			hashed := wire_slice(input, 0, input.count - remaining.count);
			hash_line := store_wire_line(*remaining, limits.line_bytes);
			if !rows || remaining.count || hash_line.count != 37 || wire_slice(hash_line, 0, 5) != "HASH " {
				return false, {};
			}


			digest := digest_128(xx hashed);
			for digest.bytes {
				if hash_line[5 + 2 * it_index] != STORE_WIRE_HEX[it >> 4] || hash_line[6 + 2 * it_index] != STORE_WIRE_HEX[it & 15] {
					return false, {};
				}
			}


			body: string = {data = body_start, count = line_start - body_start};
			return true, {body = body, rows = rows, blob_key = digest_128(xx input)};
		}


		if rows.(u64) == limits.records {
			return false, {};
		}


		rows += 1;
	}


	return false, {};
}

#scope_module

STORE_WIRE_HEX :: "0123456789ABCDEF";

store_wire_names :: (kind: Store_Wire_Kind) -> string, string {
	if kind == {
		case .DESCRIPTOR;	return "DESCRIPTOR", "jai-cache-store-descriptor/1";
		case .SOURCE;		return "SOURCE", "jai-cache-store-source/1";
		case .CONTEXT;		return "CONTEXT", "jai-cache-store-context/1";
		case .RECOVERY;		return "RECOVERY", "jai-cache-store-recovery/1";
		case .DOCUMENT;		return "DOCUMENT", "jai-cache-store-document/1";
		case .MANIFEST;		return "MANIFEST", "jai-cache-store-manifest/1";
		case .HEAD;			return "HEAD", "jai-cache-store-head/1";
	}


	return "", "";
}

wire_slice :: (text: string, offset: s64, count: s64) -> string {
	return {data = text.data + offset, count = count};
}

store_wire_prefixed :: (line: string, prefix: string, value: string) -> bool {
	return line.count == prefix.count + value.count
		&& wire_slice(line, 0, prefix.count) == prefix
		&& wire_slice(line, prefix.count, value.count) == value;
}

store_wire_line :: (remaining: *string, limit: u64) -> string {
	length: s64;
	previous: u8 = " ";
	while length < remaining.count {
		byte := remaining.*[length];
		if byte == "\n" {
			if previous == " " {
				return "";
			}


			line := wire_slice(remaining.*, 0, length);
			remaining.* = wire_slice(remaining.*, length + 1, remaining.count - length - 1);
			return line;
		}


		if (
			length.(u64) == limit
			|| byte < " " || byte > "~"
			|| (byte == " " && previous == " ")
			|| (!length && byte == "#")
		) {
			return "";
		}


		previous = byte;
		length += 1;
	}


	return "";
}
