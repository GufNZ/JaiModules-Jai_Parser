// Checks that saved Phase 7 evidence files can be read under the expected versioned text format.
// Validating saved packets separately detects damaged or incompatible receipts without rerunning measurements.

#import "Basic";
#import "String";
#import "Text_File_Handler";

main :: () {
	arguments := get_command_line_arguments();
	assert(arguments.count > 1, "Usage: phase7_evidence_check EVIDENCE_FILE ...");
	for filename: array_view(arguments, 1, arguments.count - 1) {
		assert(check_evidence(filename), "Invalid Phase 7 evidence: %", filename);
	}
	print("Phase 7 text evidence: % files checked.\n", arguments.count - 1);
}

check_evidence :: (filename: string) -> bool {
	handler := Text_File_Handler.{strip_comments_from_ends_of_lines = false};
	defer deinit(*handler);

	start_file(*handler, "Phase 7 evidence", filename);
	if handler.failed || handler.version != 1 {
		return false;
	}


	header, have_header := consume_next_line(*handler);
	if !have_header || !(header == "phase7-evidence manifest" || header == "phase7-evidence run" || header == "phase7-evidence summary" || header == "phase7-evidence samples") {
		return false;
	}


	provenance, have_provenance := consume_next_line(*handler);
	have_digest, label, digest := split_from_left(provenance, #char " ");
	if !have_provenance || !have_digest || label != "source-sha256" || !(digest == "-" || is_sha256(digest)) {
		return false;
	}


	open := false;
	have_root := false;
	records := 0;
	while true {
		line, found := consume_next_line(*handler);
		if !found {
			break;
		}


		if line == "record" {
			if open {
				return false;
			}


			open = true;
			have_root = false;
		} else if line == "end" {
			if !open || !have_root {
				return false;
			}


			open = false;
			records += 1;
		} else {
			present, kind, tail := split_from_left(line, #char "\t");
			has_value, row_path, value := split_from_left(tail, #char "\t");
			if !has_value {
				row_path = tail;
			}

			if !open || !present || !row_path || !valid_value(kind, has_value, value) {
				return false;
			}


			if !have_root {
				if row_path != "." || kind != "object" {
					return false;
				}


				have_root = true;
			} else if row_path[0] != #char "/" {
				return false;
			}
		}
	}


	return !open && (records == 1 || (header == "phase7-evidence samples" && records > 0));
}

valid_value :: (kind: string, has_value: bool, value: string) -> bool {
	if kind == "object" || kind == "array" || kind == "null" {
		return !has_value;
	}


	if !has_value || !value {
		return false;
	}


	if kind == "string" {
		return value.count >= 2 && value[0] == #char "\"" && value[value.count - 1] == #char "\"";
	}


	if kind == "bool" {
		return value == "true" || value == "false";
	}


	if kind != "number" {
		return false;
	}


	for value {
		if !((it >= #char "0" && it <= #char "9") || it == #char "-" || it == #char "+" || it == #char "." || it == #char "e" || it == #char "E") {
			return false;
		}
	}


	return true;
}

is_sha256 :: (digest: string) -> bool {
	if digest.count != 64 {
		return false;
	}


	for digest {
		if !(it >= #char "0" && it <= #char "9" || it >= #char "a" && it <= #char "f") {
			return false;
		}
	}


	return true;
}
