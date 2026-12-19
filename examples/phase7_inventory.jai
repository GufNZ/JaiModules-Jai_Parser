// Inventories local Jai sources and verifies or stages the exact files used by Phase 7 workloads.

// Identifies one corpus file by relative name, size and content fingerprint.
Source_File :: struct {
	name:	string;
	bytes:	s64;
	xxh64:	string;
}

// Describes one corpus selection, including its active file and any generated bindings.
Source_Workload :: struct {
	id:					string;
	directory:			string;
	recursive:			bool;
	activeFile:			string;
	generatedBindings:	[..]string;
	files:				[..]Source_File;
}

// Records the selection rules alongside the workloads so a later run can reproduce the corpus.
Source_Inventory :: struct {
	profile				:= "phase7-source-inventory/1";
	excludedDirectories	:= string.[".git", ".build", ".jaiParserCache"];
	fileSelection		:= "regular .jai files only; no filesystem links or import traversal";
	workloads:			[7]Source_Workload;
}

// Carries the base path and destination workload while the file visitor accumulates fingerprints.
Source_Walk :: struct {
	root:		string;
	workload:	*Source_Workload;
}

// Provides the resolved file set and active path for a runner trial.
Source_Group :: struct {
	name:	string;
	root:	string;
	active:	string;
	files:	[..]Source_File;
}

sdk_path :: (relative: string) -> string {
	path := tprint("%/../../../%", #filepath, relative);
	assert(!source_is_link(path), "Linked workload root: %", path);
	full, ok := get_absolute_path(path);
	assert(ok);
	return replace(full, "\\", "/");
}

source_visit :: (info: *File_Visit_Info, walk: *Source_Walk) {
	assert(!info.had_error, "Cannot enumerate %", info.full_name);
	if has_line(string.[".git", ".build", ".jaiParserCache"], info.short_name) || source_is_link(info.full_name) {
		info.descend_into_directory = false;
		return;
	}


	if !info.is_directory && ends_with(info.short_name, ".jai") {
		full := replace(info.full_name, "\\", "/");
		assert(begins_with(full, walk.root) && full[walk.root.count] == #char "/");
		name := copy_string(slice(full, walk.root.count + 1, full.count - walk.root.count - 1));
		bytes, ok := read_entire_file(full);
		assert(ok, "Cannot read %", full);
		defer free(bytes);

		array_add(*walk.workload.files, .{name, bytes.count, evidence_xxh64(bytes)});
	}
}

source_is_link :: (path: string) -> bool {
	#if OS == .WINDOWS {
		// File_Utilities reports symbolic links, but a junction can redirect the walk outside the workload root or back into a directory already visited.
		#import "Windows";
		#import "Windows_Utf8";
		attributes := GetFileAttributesW(utf8_to_wide(path,, temp));
		assert(attributes != INVALID_FILE_ATTRIBUTES, "Cannot inspect %", path);
		return !!(attributes & FILE_ATTRIBUTE_REPARSE_POINT);
	} else {
		Posix :: #import "POSIX";
		status: Posix.stat_t;
		assert(Posix.lstat(temp_c_string(path), *status) == 0, "Cannot inspect %", path);
		return Posix.S_ISLNK(status.st_mode);
	}
}

source_inventory :: () -> Source_Inventory {
	inventory: Source_Inventory;
	inventory.workloads = .[
		.{id = "W2-tutorials",	directory = "how_to",									activeFile = "001_first.jai"},
		.{id = "W2-invaders",	directory = "examples/invaders",	recursive = true},
		.{id = "W2-parser",		directory = "modules/Jai_Parser",						activeFile = "parser.jai"},
		.{id = "W2-basic",		directory = "modules/Basic",							activeFile = "module.jai"},
		.{id = "W3-codex-view",	directory = "examples/codex_view",	recursive = true,	activeFile = "src/main.jai"},
		.{id = "W3-parser",		directory = "modules/Jai_Parser",	recursive = true,	activeFile = "parser.jai"},
		.{id = "W3-vr",			directory = "examples/VR",			recursive = true,	activeFile = "jai_vr.jai"},
	];
	for *workload: inventory.workloads {
		root := sdk_path(workload.directory);
		walk := Source_Walk.{root, workload};
		assert(
			visit_files(
				root,
				workload.recursive,
				*walk,
				source_visit,
				visit_directories = true,
				visit_symlinks = false,
				follow_directory_symlinks = false
			)
		);
		assert(workload.files.count > 0, "Empty workload: %", workload.id);
		quick_sort(workload.files, (left, right) => compare_strings(left.name, right.name));
		if !workload.activeFile {
			workload.activeFile = workload.files[0].name;
		}
		found := false;
		for file: workload.files {
			found ||= file.name == workload.activeFile;
			if workload.id == "W3-vr" && ends_with(file.name, "/bindings.jai") {
				array_add(*workload.generatedBindings, file.name);
			}
		}
		assert(found, "Missing active file in %: %", workload.id, workload.activeFile);
	}

	return inventory;
}

inventory_text :: (inventory: Source_Inventory) -> string {
	builder: String_Builder;
	open_evidence(*builder, "manifest");
	append_evidence(*builder, inventory);
	return builder_to_string(*builder);
}

source_groups :: (inventory: Source_Inventory) -> []Source_Group {
	groups: [..]Source_Group;
	for workload: inventory.workloads {
		for generated: bool.[false, true] {
			group := Source_Group.{name = workload.id, root = sdk_path(workload.directory), active = workload.activeFile};
			for file: workload.files {
				if has_line(workload.generatedBindings, file.name) == generated {
					array_add(*group.files, file);
				}
			}
			if group.files.count {
				if generated {
					group.name = sprint("%-generated", workload.id);
					group.active = group.files[0].name;
				}
				array_add(*groups, group);
			}
		}
	}
	return groups;
}

check_corpus :: (inventory: Source_Inventory, argument: string, executable: string) -> bool {
	prefix := ifx argument == "--check-w2" then "W2-" else "W3-";
	for group: source_groups(inventory) {
		if !begins_with(group.name, prefix) {
			continue;
		}


		command: [..]string;
		array_add(*command, executable);
		array_add(*command, "--corpus-files");
		for file: group.files {
			array_add(*command, sprint("%/%", group.root, file.name));
		}
		write_string(tprint("%: % files\n", group.name, group.files.count), to_standard_error = true);
		result, stdout, stderr := run_command(..command, capture_and_return_output = true);
		write_string(stdout, to_standard_error = true);
		write_string(stderr, to_standard_error = true);
		if result.type != .EXITED || result.exit_code != 0 || !verify_group(group) {
			return false;
		}
	}
	return true;
}

verify_group :: (group: Source_Group, staged := "") -> bool {
	for file: group.files {
		if (evidence_file_hash(tprint("%/%", group.root, file.name)) != file.xxh64
			|| (staged && evidence_file_hash(tprint("%/%", staged, file.name)) != file.xxh64)
			) {
			return false;
		}
	}


	return true;
}

stage_group :: (group: Source_Group, root: string) {
	for file: group.files {
		bytes, ok := read_entire_file(tprint("%/%", group.root, file.name));
		assert(ok && evidence_xxh64(bytes) == file.xxh64, "Frozen source changed: %/%", group.name, file.name);
		defer free(bytes);

		target := tprint("%/%", root, file.name);
		assert(make_directory_if_it_does_not_exist(path_strip_filename(target), recursive = true));
		assert(write_entire_file(target, bytes));
	}
}
