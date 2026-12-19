/*
Interrupted writes and filesystem aliases must not let readers mistake an uncommitted object for the current store.
This backend is where the abstract publication protocol meets Windows file identities and handle semantics.

The protocol is portable: record binding, manifest construction, quota rules and head reconciliation do not require Win32.
This implementation combines them with Windows-only relative opens, handle identities, ACLs, owner locking, inventory and atomic replacement.
A port can reuse the wire and record modules, but must supply and qualify those native guarantees before sharing the publication workflow.
*/

#if TEST_HOOKS {
	// Identifies observable publication boundaries for Windows store interruption tests.
	Store_Publication_Checkpoint :: enum {
		STAGED;			// The staged file is ready for installation.
		INSTALLED;		// An immutable blob has been installed.
		HEAD_REPLACED;	// The head replacement has completed.
		QUARANTINED;	// Displaced store data has been moved into quarantine.
	}

	// Separates staging operations so the native attempt ledger can distinguish preparation from cleanup.
	Store_Staging_Attempt :: enum {
		WRITE;		// Write bytes to the staged file.
		FLUSH;		// Flush the staged file before making it visible.
		DISCARD;	// Remove a staged file that is no longer needed.
	}

	// Separates pathname resolution from handle-based checks in the native attempt ledger.
	Store_Metadata_Attempt :: enum {
		DRIVE_LOOKUP;		// Resolve a drive prefix to a Windows volume name before opening the anchor.
		VOLUME_DEVICE;		// Inspect the open volume's device class and remote-device flag.
		VOLUME_FILESYSTEM;	// Check the filesystem name on the same open volume handle.
		SECURITY;			// Read the verified object's owner and DACL before admitting it.
	}

	test_store_read_open_file :: store_read_open_file;
	test_store_open_file_identity :: store_open_file_identity;
	test_store_quarantine_windows_layout :: store_quarantine_windows_layout;
	test_store_same_file :: store_same_file;
	test_store_acquire_owner_lock :: store_acquire_owner_lock;
	test_store_write_staging :: store_write_staging;
	test_store_install_blob :: store_install_blob;
	test_store_publish_head :: store_publish_head;
	test_store_open_directory :: store_open_directory;
	test_store_private_acl :: store_private_acl;
	test_store_process_user :: store_process_user;
	test_store_admit_windows_root :: store_admit_windows_root;
	test_store_admit_windows_policy :: store_admit_windows_policy;
	test_store_close_windows_root :: store_close_windows_root;
	test_store_reconcile_head :: store_reconcile_head;
	test_store_reconcile_pending :: store_reconcile_pending;
	test_store_read_blob_record :: store_read_blob_record;
	test_store_read_committed_manifest :: store_read_committed_manifest;
	test_store_read_recovery :: store_read_recovery;
	test_store_free_recovery :: store_free_recovery;
	test_store_mark_committed :: store_mark_committed;
	test_store_free_marks :: store_free_marks;
	test_store_blob_marked :: store_blob_marked;
	test_store_collect_windows :: store_collect_windows;
	test_store_root_accepts_bootstrap :: store_root_accepts_bootstrap;
	test_store_bootstrap_windows :: store_bootstrap_windows;
	test_store_prepare_windows_layout :: store_prepare_windows_layout;
	test_store_prepare_windows_writer :: store_prepare_windows_writer;
	test_store_compare_source_proposal :: store_compare_source_proposal;
	test_store_publish_source_proposal :: store_publish_source_proposal;
	test_store_merge_intent :: store_merge_intent;
	test_store_free_intent_merge :: store_free_intent_merge;
	test_store_measure_usage :: store_measure_usage;
	test_store_commit_intent :: store_commit_intent;

	test_store_publication_checkpoint: #type (checkpoint: Store_Publication_Checkpoint, sequence: u64, ordinal: u64);
	test_store_report_uncertain_after_replace: #type (sequence: u64) -> bool;
	test_store_open_attempt: #type (parent: HANDLE, name: []u16, access: u32, disposition: u32, directory: bool);
	test_store_metadata_attempt: #type (operation: Store_Metadata_Attempt, handle: HANDLE, path: []u16);
	test_store_collection_delete_attempt: #type (parent: HANDLE, file: HANDLE, name: []u16);
	test_store_staging_attempt: #type (operation: Store_Staging_Attempt, parent: HANDLE, name: []u16, bytes: u32);
	test_store_reject_staging: #type (operation: Store_Staging_Attempt) -> bool;
	test_store_reject_blob_install: #type () -> bool;
	test_store_reject_head_replace: #type () -> bool;
	test_store_rename_attempt: #type (source_parent: HANDLE, source: []u16, target_parent: HANDLE, target: []u16, replace: bool);

}

#scope_module

// Distinguishes missing data from errors that prevent a reliable Windows store read.
Store_Read_Failure :: enum u8 {
	NONE;			// The read completed successfully.
	NOT_FOUND;		// The requested store file does not exist.
	IO_ERROR;		// A native operation needed for the read failed.
	INVALID_SIZE;	// The observed size is not usable within the read bounds.
	UNSAFE_FILE;	// The object is not an admissible store file.
	OUT_OF_MEMORY;	// The read buffer could not be allocated.
}

// Matches the Windows query buffer used to inspect file attributes and reparse tags together.
Store_File_Attribute_Tag :: struct {
	attributes:		u32;
	reparse_tag:	u32;
}

// Carries filesystem identity evidence so the code can compare opened objects rather than names.
Store_File_Identity :: struct {
	volume_serial:	u64;
	file_id:		[16]u8;
}

// Separates lock contention from other reasons store ownership cannot be acquired.
Store_Lock_Failure :: enum u8 {
	NONE;				// The lock was acquired.
	CONTENDED;			// Another handle holds a conflicting lock.
	UNSAFE_FILE;		// The lock file failed the store safety checks.
	UNSUPPORTED_VOLUME;	// The volume does not meet the store's requirements.
	IO_ERROR;			// A native operation needed for locking failed.
}

// Keeps the Windows handles and root state used to access store contents under the admitted root.
Store_Windows_Root :: struct {
	ancestors:	[128]HANDLE;
	count:		s64;
	directory:	HANDLE;
	identity:	Store_File_Identity;
	lock:		HANDLE;
	pending:	Store_Pending_Head;
}

// Holds a prepared head change until its installation and publication outcome are known.
Store_Pending_Head :: struct {
	proposal:		[]u8;
	predecessor:	[]u8;
	allocator:		Allocator;
	epoch:			u64;
	sequence:		u64;
	ordinal:		u64;
	staged:			Store_File_Identity;
}

// Summarizes counted store resources for quota checks and maintenance results.
Store_Usage :: struct {
	bytes:				u64;
	files:				u64;
	staging_bytes:		u64;
	quarantine_bytes:	u64;
}

// Couples usage observations with scan state so incomplete measurements are not treated as authoritative.
Store_Usage_Scan :: struct {
	usage:				Store_Usage;
	limits:				Store_Limits;
	parent:				HANDLE;
	identity:			Store_File_Identity;
	// Selects the managed directory layout permitted at this scan level.
	level:				enum {
		ROOT;		// Scan the store root for managed directories.
		STAGING;	// Scan temporary files in the staging directory.
		BLOBS;		// Scan the directory containing blob shards.
		SHARD;		// Scan the files for one blob key prefix.
		QUARANTINE;	// Scan the quarantine container for displaced generations.
		PRESERVED;	// Scan data within a preserved generation.
	};
	collection:			*Store_Collection_Scan;
	shard:				u8;
	quarantine_epochs:	u64;
	seen_staging:		bool;
	seen_blobs:			bool;
	validate_files:		bool;
	delete_preserved:	bool;
	in_quarantine:		bool;
}

// Tracks observed collection work and its outcome while inspecting or removing store contents.
Store_Collection_Scan :: struct {
	marks:			*Store_Blob_Marks;
	writer_epoch:	u64;
	sweep:			bool;
	removed:		u64;
	measure_bytes:	bool;
	eligible_bytes:	u64;
}

// Matches the native ACL header needed to inspect store access rules.
Store_Native_Acl :: struct {
	revision:	u8;
	reserved:	u8;
	size:		u16;
	ace_count:	u16;
	reserved2:	u16;
}

// Matches the native access entry layout used when checking permissions on store objects.
Store_Native_Access_Ace :: struct {
	kind:		u8;
	flags:		u8;
	size:		u16;
	mask:		u32;
	sid_start:	u32;
}

store_advapi32 :: #system_library "advapi32";

// Identifies why a Windows store write failed before it could be published.
Store_Staging_Failure :: enum u8 {
	NONE;				// The staging operation succeeded.
	ALREADY_PRESENT;	// The destination already contains the exact required blob.
	INVALID;			// The staged bytes or operation arguments are invalid.
	UNSAFE_DIRECTORY;	// A staging or destination directory failed verification.
	COLLISION;			// The destination name is occupied by different bytes.
	IO_ERROR;			// A native staging operation failed.
}

// Distinguishes present, absent, and untrustworthy persisted head observations.
Store_Head_Observation :: enum u8 {
	PROPOSAL;		// The current head matches the proposed state exactly.
	PREDECESSOR;	// The current head matches the expected prior state, including prior absence.
	DIFFERENT_HEAD;	// A readable head matches neither proposal nor predecessor.
	UNREADABLE;		// The current head could not be read reliably.
}

// Keeps the result of reading a Windows store head together with the evidence used to interpret it.
Store_Windows_Head :: struct {
	bytes:		[]u8;
	record:		Store_Wire_Decoded;
	identity:	Store_File_Identity;
}

// Tracks reachable blobs so collection can distinguish live storage from removable data.
Store_Blob_Marks :: struct {
	keys:		[]Digest_128;
	count:		s64;
	allocator:	Allocator;
}

// A reachable source blob and the exact wire length declared by its reference.
Store_Source_Reference :: struct {
	key:		Digest_128;
	wire_bytes:	u64;
}

// Bounded scratch storage for collecting source references while marking roots.
Store_Source_References :: struct {
	entries:	[]Store_Source_Reference;
	count:		s64;
}

// Accumulates the state needed to merge queued changes before publishing a store update.
Store_Intent_Merge :: struct {
	references:	[]Store_Intent_Document_Ref;
	edits:		[]Store_Intent_Artifacts;
	count:		s64;
	bytes:		u64;
	allocator:	Allocator;
}

// Describes the disposition of a source publication attempt on disk.
Store_Source_Publication :: enum u8 {
	COMMITTED;				// The proposed source head was published.
	ALREADY_COMMITTED;		// The exact proposal was already authoritative.
	REJECTED;				// The intent or current store state did not permit publication.
	PRESSURE;				// The configured store budget did not admit the write.
	TECHNICAL_PRESSURE;		// Internal capacity limits prevented publication.
	IO_ERROR;				// A known native I/O failure prevented publication.
	UNCERTAIN;				// The authoritative state could not be reconciled after the attempt.
	COMMITTED_OVERSIZED;	// The proposed head was published using the configured byte exception.
	UNCERTAIN_OVERSIZED;	// A byte exception is pending authoritative head reconciliation.
}

// Classifies why an attempted head update could not be completed safely.
Store_Head_Failure :: enum u8 {
	NONE;				// The expected head is authoritative.
	INVALID;			// The replacement arguments or proposed head record are invalid.
	UNSAFE_DIRECTORY;	// A directory needed for replacement failed verification.
	STALE;				// The current head no longer matches the replacement precondition.
	IO_ERROR;			// A native failure prevented replacement without making the head uncertain.
	UNCERTAIN;			// The result of attempting replacement cannot be established.
}

// Reports what was found or established when examining the store directory layout.
Store_Layout_Outcome :: enum u8 {
	READY;						// The layout is recognised and usable.
	INITIALISATION_REQUIRED;	// The store is not initialised and needs bootstrap.
	CONFIGURATION_REQUIRED;		// The observed layout requires explicit configuration.
	UNAVAILABLE;				// The root or required layout could not be used.
	UNCERTAIN;					// The layout scan cannot establish a trustworthy state.
}

// Reports whether the initial store state could be recognized or established.
Store_Bootstrap_Outcome :: enum u8 {
	COMMITTED;		// The initial head is authoritative.
	NOT_AUTHORISED;	// The caller has not authorised initialisation.
	NOT_EMPTY;		// Existing store contents prevent bootstrap.
	NOT_PREPARED;	// The required empty layout could not be prepared.
	INCOMPLETE;		// Bootstrap stopped before committing the initial state.
	UNCERTAIN;		// Bootstrap could not establish whether the initial head committed.
}

// Identifies store-managed directories so scans and cleanup apply the correct rules.
Store_Directory_Kind :: enum u8 {
	STAGING;	// Temporary files awaiting publication or cleanup.
	BLOBS;		// Root directory for immutable blob shards.
	SHARD;		// Directory containing the blobs for one key prefix.
}

store_admit_windows_policy :: (
	policy: Store_Policy,
	project: Path_Value,
	policy_version: u32,
	root: *Store_Windows_Root,
	allocator: Allocator = context.allocator,
	create_default := false
) -> (status: Store_Policy_Status, failure: Store_Lock_Failure, limits: Store_Limits) {
	status, resolved, limits := resolve_store_policy(policy, project, policy_version, allocator);
	if status != .READY {
		return status, .NONE, limits;
	}


	defer free(resolved.root.code_units.data,, allocator);

	count := resolved.root.code_units.count / 2;
	if count > 32767 {
		return .READY, .UNSAFE_FILE, limits;
	}


	units: [32767]u16;
	bytes := resolved.root.code_units;
	for 0..count - 1 {
		units[it] = bytes[it * 2].(u16) | (bytes[it * 2 + 1].(u16) << 8);
	}

	return .READY, store_admit_windows_root({count, units.data}, root, create_default && !policy.root.code_units.count), limits;
}

store_close_windows_root :: (root: *Store_Windows_Root) -> bool {
	if root.pending.proposal.count {
		return false;
	}


	if root.lock {
		CloseHandle(root.lock);
	}

	while root.count > 0 {
		root.count -= 1;
		CloseHandle(root.ancestors[root.count]);
	}

	root.* = {};
	return true;
}

store_admit_windows_root :: (path: []u16, root: *Store_Windows_Root, create_private_root := false) -> Store_Lock_Failure {
	if root.count || root.lock || path.count < 4 || path.count > 32767 {
		return .UNSAFE_FILE;
	}


	letter := path[0] | 0x20;
	if letter < #char "a" || letter > #char "z" || path[1] != #char ":" || !store_windows_separator(path[2]) {
		return .UNSUPPORTED_VOLUME;
	}


	drive := u16.[path[0], #char ":", #char "\\", 0];
	volume: [64]u16;
	#if TEST_HOOKS {
		if test_store_metadata_attempt {
			test_store_metadata_attempt(.DRIVE_LOOKUP, null, .{3, drive.data});
		}
	}
	if !GetVolumeNameForVolumeMountPointW(drive.data, volume.data, volume.count) {
		return .UNSUPPORTED_VOLUME;
	}


	access := (FILE_GENERIC_READ | FILE_GENERIC_EXECUTE | STORE_SYNCHRONIZE).(u32);
	sharing := (FILE_SHARE_READ | FILE_SHARE_WRITE).(u32);
	#if TEST_HOOKS {
		if test_store_open_attempt {
			count := 0;
			while volume[count] != 0 {
				count += 1;
			}

			test_store_open_attempt(null, .{count, volume.data}, access, OPEN_EXISTING, true);
		}
	}

	anchor := CreateFileW(volume.data, access, sharing, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | 0x00200000);
	if anchor == INVALID_HANDLE_VALUE {
		return .IO_ERROR;
	}


	root.ancestors[0] = anchor;
	root.count = 1;
	defer {
		if !root.lock {
			store_close_windows_root(root);
		}
	}

	anchor_failure, anchor_identity := store_check_open_root(anchor);
	if anchor_failure != .NONE {
		return anchor_failure;
	}


	end := path.count;
	if store_windows_separator(path[end - 1]) {
		end -= 1;
	}

	start := 3;
	parent := anchor;
	for start..end {
		if it < end && !store_windows_separator(path[it]) {
			if !path[it] || path[it] == #char ":" || path[it] == #char "?" || path[it] == #char "*" {
				return .UNSAFE_FILE;
			}


			continue;
		}


		if it == start || it - start > 255 || path[it - 1] == #char "." || path[it - 1] == #char " " || root.count == root.ancestors.count {
			return .UNSAFE_FILE;
		}


		desired_access := access;
		if it == end {
			desired_access |= FILE_GENERIC_WRITE;
		}

		component := ([]u16).{it - start, path.data + start};
		status, directory := store_open_relative_file(parent, component, desired_access, STORE_FILE_OPEN, sharing, STORE_FILE_DIRECTORY_FILE);
		if create_private_root && it == end && status == STORE_STATUS_OBJECT_NAME_NOT_FOUND {
			security := store_private_root_descriptor();
			if !security {
				return .UNSAFE_FILE;
			}


			defer LocalFree(security);

			status, directory = store_open_relative_file(parent, component, desired_access, STORE_FILE_OPEN_IF, sharing, STORE_FILE_DIRECTORY_FILE, security);
		}


		if status < 0 {
			return .IO_ERROR;
		}


		root.ancestors[root.count] = directory;
		root.count += 1;
		failure, identity := store_check_open_root(directory);
		if failure != .NONE {
			return failure;
		}


		if identity.volume_serial != anchor_identity.volume_serial {
			return .UNSAFE_FILE;
		}


		parent = directory;
		root.identity = identity;
		start = it + 1;
	}

	if !store_private_acl(parent) {
		return .UNSAFE_FILE;
	}


	failure, lock := store_acquire_owner_lock(parent);
	if failure != .NONE {
		return failure;
	}


	root.lock = lock;
	root.directory = parent;
	return .NONE;
}

store_windows_separator :: (unit: u16) -> bool {
	return unit == #char "\\" || unit == #char "/";
}

store_root_accepts_bootstrap :: (root: *Store_Windows_Root, allow_quarantine := false) -> bool {
	header :: #run store_full_directory_name_offset();

	if !root.lock {
		return false;
	}


	failure, identity := store_check_open_root(root.directory);
	if failure != .NONE || !store_same_file(identity, root.identity) || !store_private_acl(root.directory) {
		return false;
	}


	buffer: [512]u64;
	capacity := size_of(type_of(buffer));
	class := FILE_INFO_BY_HANDLE_CLASS.FileFullDirectoryRestartInfo;
	lock_name := u16.[#char "o", #char "w", #char "n", #char "e", #char "r", #char ".", #char "l", #char "o", #char "c", #char "k"];
	seen_lock := false;
	seen_quarantine := false;
	entries := 0;
	while store_get_file_information(root.directory, class, buffer.data, capacity.(u32)) {
		class = .FileFullDirectoryInfo;
		offset: s64;
		while true {
			entries += 1;
			if entries > (ifx allow_quarantine then 4 else 3) || offset > capacity - header {
				return false;
			}


			entry := (buffer.data.(*u8) + offset).(*FILE_FULL_DIR_INFO);
			length := entry.FileNameLength.(s64);
			if !length || (length & 1) || length > capacity - offset - header {
				return false;
			}


			name := entry.FileName.data;
			dot := length == 2 && name[0] == #char ".";
			dot_dot := length == 4 && name[0] == #char "." && (name + 1).* == #char ".";
			if !dot && !dot_dot {
				units := ([]u16).{length / 2, name};
				if allow_quarantine && !seen_quarantine && store_usage_name_is(units, "quarantine") {
					if !(entry.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) || entry.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT {
						return false;
					}


					seen_quarantine = true;
				} else if !seen_lock && length == size_of(type_of(lock_name)) && !memcmp(name, lock_name.data, length) {
					seen_lock = true;
				} else {
					return false;
				}
			}


			next := entry.NextEntryOffset.(s64);
			if !next {
				break;
			}


			if next < header + length || (next & 7) || next > capacity - offset {
				return false;
			}


			offset += next;
		}
	}


	return GetLastError() == 18 && seen_lock;
}

store_measure_usage :: (
	root: *Store_Windows_Root,
	limits: Store_Limits,
	collection: *Store_Collection_Scan = null,
	allow_incomplete := false,
	validate_files := false
) -> (ok: bool, usage: Store_Usage) {
	if !root.lock {
		return false, {};
	}


	scan := Store_Usage_Scan.{limits = limits, collection = collection, parent = root.directory, identity = root.identity, validate_files = validate_files};
	if !store_visit_usage_entries(root.directory, *scan) {
		return false, {};
	}


	for Store_Directory_Kind.[.STAGING, .BLOBS] {
		seen := ifx it == .STAGING
			then scan.seen_staging
			else scan.seen_blobs;
		if !seen && allow_incomplete {
			continue;
		}


		failure, directory, identity := store_open_directory(root.directory, root.identity, it, false);
		if failure != .NONE {
			return false, {};
		}


		defer CloseHandle(directory);

		if !store_private_acl(directory, false) {
			return false, {};
		}


		scan.parent = directory;
		scan.identity = identity;
		scan.level = ifx it == .STAGING then .STAGING else .BLOBS;
		if !store_visit_usage_entries(directory, *scan) {
			return false, {};
		}
	}


	return true, scan.usage;
}

store_visit_usage_entries :: (directory: HANDLE, scan: *Store_Usage_Scan) -> bool {
	header :: #run store_full_directory_name_offset();

	buffer: [512]u64;
	capacity := size_of(type_of(buffer));
	class := FILE_INFO_BY_HANDLE_CLASS.FileFullDirectoryRestartInfo;
	while store_get_file_information(directory, class, buffer.data, capacity.(u32)) {
		class = .FileFullDirectoryInfo;
		offset: s64;
		while true {
			if offset > capacity - header {
				return false;
			}


			entry := (buffer.data.(*u8) + offset).(*FILE_FULL_DIR_INFO);
			length := entry.FileNameLength.(s64);
			if !length || (length & 1) || length > capacity - offset - header {
				return false;
			}


			name := ([]u16).{length / 2, entry.FileName.data};
			dot := name[0] == #char "." && (name.count == 1 || (name.count == 2 && name[1] == #char "."));
			if !dot && !store_count_usage_entry(scan, name, entry.FileAttributes, entry.EndOfFile.QuadPart) {
				return false;
			}


			next := entry.NextEntryOffset.(s64);
			if !next {
				break;
			}


			if next < header + length || (next & 7) || next > capacity - offset {
				return false;
			}


			offset += next;
		}
	}


	return GetLastError() == 18;
}

store_count_usage_entry :: (scan: *Store_Usage_Scan, name: []u16, attributes: u32, length: s64) -> bool {
	if attributes & FILE_ATTRIBUTE_REPARSE_POINT {
		return false;
	}


	directory := !!(attributes & FILE_ATTRIBUTE_DIRECTORY);
	if scan.level == .ROOT {
		if directory {
			if store_usage_name_is(name, "quarantine") {
				return store_scan_preserved_directory(scan, name, .QUARANTINE);
			}


			if store_usage_name_is(name, "staging") {
				scan.seen_staging = true;
				return true;
			}


			if store_usage_name_is(name, "blobs") {
				scan.seen_blobs = true;
				return true;
			}


			return false;
		}


		if store_usage_name_is(name, "owner.lock") {
			return true;
		}


		if !store_usage_name_is(name, "descriptor.txt") && !store_usage_name_is(name, "head.txt") {
			return false;
		}

	} else if scan.level == .QUARANTINE {
		if !directory || name.count != 16 || scan.quarantine_epochs >= scan.limits.elements {
			return false;
		}


		epoch_ok, epoch := store_read_name_hex(name);
		if !epoch_ok || !epoch {
			return false;
		}


		scan.quarantine_epochs += 1;
		return store_scan_preserved_directory(scan, name, .PRESERVED);
	} else if scan.level == .PRESERVED {
		if directory {
			if store_usage_name_is(name, "staging") {
				return store_scan_preserved_directory(scan, name, .STAGING);
			}


			if store_usage_name_is(name, "blobs") {
				return store_scan_preserved_directory(scan, name, .BLOBS);
			}


			return false;
		}


		if !store_usage_name_is(name, "descriptor.txt") && !store_usage_name_is(name, "head.txt") {
			return false;
		}
	} else if scan.level == .BLOBS {
		if !directory || name.count != 2 {
			return false;
		}


		shard: u8;
		for name {
			if it >= #char "0" && it <= #char "9" {
				shard = (shard << 4) + (it - #char "0").(u8);
			} else if it >= #char "A" && it <= #char "F" {
				shard = (shard << 4) + (it - #char "A" + 10).(u8);
			} else {
				return false;
			}
		}

		if scan.delete_preserved {
			return store_scan_preserved_directory(scan, name, .SHARD);
		}


		failure, child, identity := store_open_directory(scan.parent, scan.identity, .SHARD, false, shard);
		if failure != .NONE {
			return false;
		}


		defer CloseHandle(child);

		if !store_private_acl(child, false) {
			return false;
		}


		parent := scan.parent;
		parent_identity := scan.identity;
		scan.level = .SHARD;
		scan.parent = child;
		scan.identity = identity;
		scan.shard = shard;
		ok := store_visit_usage_entries(child, scan);
		scan.level = .BLOBS;
		scan.parent = parent;
		scan.identity = parent_identity;
		return ok;
	}


	if directory || length < 0 || scan.usage.files >= scan.limits.files || length.(u64) > scan.limits.disk_bytes - scan.usage.bytes {
		return false;
	}


	scan.usage.files += 1;
	scan.usage.bytes += length.(u64);
	if scan.in_quarantine {
		scan.usage.quarantine_bytes += length.(u64);
	} else if scan.level == .STAGING {
		scan.usage.staging_bytes += length.(u64);
	}

	if scan.collection && (scan.level == .STAGING || scan.level == .SHARD) {
		return store_visit_collection_file(scan, name, length);
	}


	if scan.validate_files {
		return store_check_inventory_file(scan.parent, scan.identity, name, length, scan.delete_preserved);
	}


	return true;
}

store_scan_preserved_directory :: (scan: *Store_Usage_Scan, name: []u16, level: type_of(Store_Usage_Scan.level)) -> bool {
	access: u32;
	if scan.delete_preserved {
		access = STORE_DELETE;
	}
	use_disposition := scan.delete_preserved && level != .QUARANTINE;
	failure, directory, identity := store_open_named_directory(scan.parent, scan.identity, name, STORE_FILE_OPEN, access);
	if failure != .NONE {
		return false;
	}


	defer CloseHandle(directory);

	if !store_private_acl(directory, false) {
		return false;
	}


	parent := scan.parent;
	parent_identity := scan.identity;
	previous_level := scan.level;
	collection := scan.collection;
	in_quarantine := scan.in_quarantine;
	scan.parent = directory;
	scan.identity = identity;
	scan.level = level;
	scan.collection = null;
	scan.in_quarantine = in_quarantine || level == .PRESERVED;
	ok := store_visit_usage_entries(directory, scan);
	scan.parent = parent;
	scan.identity = parent_identity;
	scan.level = previous_level;
	scan.collection = collection;
	scan.in_quarantine = in_quarantine;
	if !ok || !use_disposition {
		return ok;
	}


	delete_directory: BOOL = 1;
	#if TEST_HOOKS {
		if test_store_collection_delete_attempt {
			test_store_collection_delete_attempt(parent, directory, name);
		}
	}
	return !!SetFileInformationByHandle(directory, .FileDispositionInfo, *delete_directory, size_of(BOOL));
}

store_delete_quarantine_epochs :: (root: *Store_Windows_Root, epochs: []u64, limits: Store_Limits) -> (complete: bool, attempted: bool) {
	if !root.lock || root.pending.proposal.count || !epochs.count || epochs.count.(u64) > limits.elements {
		return false, false;
	}


	previous: u64;
	for epochs {
		if it <= previous {
			return false, false;
		}
		previous = it;
	}


	quarantine_name := u16.[#char "q", #char "u", #char "a", #char "r", #char "a", #char "n", #char "t", #char "i", #char "n", #char "e"];
	failure, quarantine, identity := store_open_named_directory(root.directory, root.identity, quarantine_name, STORE_FILE_OPEN);
	if failure != .NONE {
		return false, false;
	}


	defer CloseHandle(quarantine);

	if !store_private_acl(quarantine, false) {
		return false, false;
	}


	for deleting: bool.[false, true] {
		scan := Store_Usage_Scan.{limits = limits, parent = quarantine, identity = identity, validate_files = true, delete_preserved = deleting};
		for epoch: epochs {
			name: [16]u16;
			store_write_staging_hex(name.data, epoch);
			if !store_scan_preserved_directory(*scan, name, .PRESERVED) {
				return false, deleting;
			}
		}
	}


	return true, true;
}

store_visit_collection_file :: (scan: *Store_Usage_Scan, name: []u16, length: s64) -> bool {
	collection := scan.collection;
	eligible: bool;
	if scan.level == .SHARD {
		if name.count != 36 || !store_usage_name_is(.{4, name.data + 32}, ".txt") {
			return false;
		}


		key: Digest_128;
		for * key.bytes {
			ok, byte := store_read_name_hex(.{2, name.data + 2 * it_index});
			if !ok {
				return false;
			}
			it.* = byte.(u8);
		}

		if key.bytes[0] != scan.shard {
			return false;
		}


		eligible = !store_blob_marked(collection.marks, key);
	} else {
		if (
			name.count != 54 || name[16] != #char "-" || name[33] != #char "-"
			|| !store_usage_name_is(.{4, name.data + 50}, ".tmp")
		) {
			return false;
		}


		epoch_ok, epoch := store_read_name_hex(.{16, name.data});
		sequence_ok, _ := store_read_name_hex(.{16, name.data + 17});
		ordinal_ok, ordinal := store_read_name_hex(.{16, name.data + 34});
		if !epoch_ok || !epoch || !sequence_ok || !ordinal_ok || !ordinal {
			return false;
		}


		eligible = epoch < collection.writer_epoch;
	}

	delete_entry := eligible && collection.sweep;
	if !store_check_inventory_file(scan.parent, scan.identity, name, length, delete_entry) {
		return false;
	}


	if delete_entry {
		collection.removed += 1;
	} else if eligible && collection.measure_bytes && !collection.sweep {
		collection.eligible_bytes += length.(u64);
	}

	return true;
}

store_check_inventory_file :: (parent: HANDLE, parent_identity: Store_File_Identity, name: []u16, length: s64, delete_entry: bool) -> bool {
	access: u32 = FILE_GENERIC_READ | STORE_SYNCHRONIZE;
	if delete_entry {
		access |= STORE_DELETE;
	}
	status, file := store_open_relative_file(parent, name, access, STORE_FILE_OPEN);
	if status < 0 {
		return false;
	}


	defer CloseHandle(file);

	identity_ok, identity := store_open_file_identity(file);
	size_failure, size := store_open_file_size(file);
	if !identity_ok || identity.volume_serial != parent_identity.volume_serial || size_failure != .NONE || size != length || !store_private_acl(file, false) {
		return false;
	}


	if delete_entry {
		delete_file: BOOL = 1;
		#if TEST_HOOKS {
			if test_store_collection_delete_attempt {
				test_store_collection_delete_attempt(parent, file, name);
			}
		}

		if !SetFileInformationByHandle(file, .FileDispositionInfo, *delete_file, size_of(BOOL)) {
			return false;
		}
	}

	return true;
}

store_read_name_hex :: (units: []u16) -> (ok: bool, value: u64) {
	value: u64;
	for units {
		if it >= #char "0" && it <= #char "9" {
			value = (value << 4) + (it - #char "0");
		} else if it >= #char "A" && it <= #char "F" {
			value = (value << 4) + (it - #char "A" + 10);
		} else {
			return false, 0;
		}
	}

	return true, value;
}

store_collect_windows :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	limits: Store_Limits,
	writer_epoch: u64,
	allocator: Allocator = context.allocator,
	cleanup_bytes: *u64 = null
) -> (complete: bool, removed: u64) {
	if !writer_epoch || root.pending.proposal.count {
		return false, 0;
	}


	failure, head := store_read_owned_head(root, binding, limits.wire, allocator);
	if failure != .NONE {
		return false, 0;
	}


	defer store_free_windows_head(*head, allocator);

	available := limits.wire;
	if !store_reserve_decoded_bytes(*available, *head.record, head.bytes.count.(u64)) {
		return false, 0;
	}


	mark_failure, marks, manifest_key := store_mark_committed(root, binding, available, allocator);
	if mark_failure != .NONE {
		return false, 0;
	}


	defer store_free_marks(*marks);

	if (
		!store_charge_intent_items(*available, marks.keys.count, size_of(Digest_128))
		|| manifest_key != store_reference_key(head.record.values, 4)
	) {
		return false, 0;
	}


	collection := Store_Collection_Scan.{marks = *marks, writer_epoch = writer_epoch, measure_bytes = !!cleanup_bytes};
	if !store_measure_usage(root, limits, *collection) {
		return false, 0;
	}


	observed_failure, observed := store_read_owned_head(root, binding, available, allocator);
	if observed_failure != .NONE {
		return false, 0;
	}


	same := store_same_file(head.identity, observed.identity) && bytes_equal(head.bytes, observed.bytes);
	store_free_windows_head(*observed, allocator);
	if !same {
		return false, 0;
	}


	collection.sweep = true;
	complete := store_measure_usage(root, limits, *collection);
	if complete && cleanup_bytes {
		cleanup_bytes.* = collection.eligible_bytes;
	}

	return complete, collection.removed;
}

store_usage_name_is :: (units: []u16, ascii: string) -> bool {
	if units.count != ascii.count {
		return false;
	}


	for units {
		if it != ascii[it_index] {
			return false;
		}
	}


	return true;
}

store_full_directory_name_offset :: () -> s64 {
	for type_info(FILE_FULL_DIR_INFO).members {
		if it.name == "FileName" {
			return it.offset_in_bytes;
		}
	}

	assert(false);
	return -1;
}

store_check_open_root :: (root: HANDLE) -> (failure: Store_Lock_Failure, identity: Store_File_Identity) {
	standard: FILE_STANDARD_INFO;
	tag: Store_File_Attribute_Tag;
	if (
		!store_get_file_information(root, .FileStandardInfo, *standard, size_of(FILE_STANDARD_INFO))
		|| !store_get_file_information(root, .FileAttributeTagInfo, *tag, size_of(Store_File_Attribute_Tag))
	) {
		return .IO_ERROR, {};
	}


	if !standard.Directory || standard.DeletePending || (tag.attributes & FILE_ATTRIBUTE_REPARSE_POINT) {
		return .UNSAFE_FILE, {};
	}


	device: Store_Native_Volume_Device;
	io_status: Store_Native_IO_Status;
	#if TEST_HOOKS {
		if test_store_metadata_attempt {
			test_store_metadata_attempt(.VOLUME_DEVICE, root, []);
		}
	}
	if NtQueryVolumeInformationFile(root, *io_status, *device, size_of(Store_Native_Volume_Device), STORE_FILE_FS_DEVICE_INFORMATION) < 0 {
		return .IO_ERROR, {};
	}


	if device.kind != STORE_FILE_DEVICE_DISK || (device.characteristics & STORE_FILE_REMOTE_DEVICE) {
		return .UNSUPPORTED_VOLUME, {};
	}


	filesystem: [16]u16;
	#if TEST_HOOKS {
		if test_store_metadata_attempt {
			test_store_metadata_attempt(.VOLUME_FILESYSTEM, root, []);
		}
	}
	if !GetVolumeInformationByHandleW(root, null, 0, null, null, null, filesystem.data, filesystem.count) {
		return .IO_ERROR, {};
	}


	ntfs := u16.[#char "N", #char "T", #char "F", #char "S", 0];
	refs := u16.[#char "R", #char "e", #char "F", #char "S", 0];
	if memcmp(filesystem.data, ntfs.data, size_of(type_of(ntfs))) && memcmp(filesystem.data, refs.data, size_of(type_of(refs))) {
		return .UNSUPPORTED_VOLUME, {};
	}


	ok, identity := store_open_file_identity(root);
	if !ok {
		return .IO_ERROR, {};
	}


	return .NONE, identity;
}

store_process_user :: (storage: *[16]u64) -> (sid: *void) {
	token: HANDLE;
	if !OpenProcessToken(GetCurrentProcess(), 0x0008, *token) {
		return null;
	}


	defer CloseHandle(token);

	needed: u32;
	if !GetTokenInformation(token, 1, storage.data, size_of(type_of(storage.*)), *needed) {
		return null;
	}


	return (cast(* *void) storage.data).*;
}

store_private_acl :: (directory: HANDLE, require_protected: bool = true) -> bool {
	token_user: [16]u64;
	user_sid := store_process_user(*token_user);
	if !user_sid {
		return false;
	}


	owner: *void;
	dacl: *Store_Native_Acl;
	descriptor: *void;
	#if TEST_HOOKS {
		if test_store_metadata_attempt {
			test_store_metadata_attempt(.SECURITY, directory, []);
		}
	}
	if GetSecurityInfo(directory, 1, 0x0005, *owner, null, *dacl, null, *descriptor) != 0 {
		return false;
	}


	defer LocalFree(descriptor);

	control: u16;
	revision: u32;
	if (
		!owner || !dacl || !EqualSid(owner, user_sid)
		|| !GetSecurityDescriptorControl(descriptor, *control, *revision)
		|| (require_protected && !(control & 0x1000)) || !dacl.ace_count
	) {
		return false;
	}


	for 0..dacl.ace_count - 1 {
		ace: *Store_Native_Access_Ace;
		if !GetAce(dacl, it.(u32), *ace) || ace.kind != 0 || ace.size < size_of(Store_Native_Access_Ace) {
			return false;
		}


		if !EqualSid(*ace.sid_start, user_sid) && !IsWellKnownSid(*ace.sid_start, 22) && !IsWellKnownSid(*ace.sid_start, 26) {
			return false;
		}
	}


	return true;
}

store_private_root_descriptor :: () -> *void {
	token_user: [16]u64;
	user_sid := store_process_user(*token_user);
	sid_text: *u8;
	if !user_sid || !ConvertSidToStringSidA(user_sid, *sid_text) {
		return null;
	}


	defer LocalFree(sid_text);

	sid := to_string(sid_text);
	sddl := tprint("O:%D:P(A;OICI;FA;;;%)", sid, sid);
	descriptor: *void;
	if !ConvertStringSecurityDescriptorToSecurityDescriptorA(sddl.data, 1, *descriptor, null) {
		return null;
	}


	return descriptor;
}

ConvertSidToStringSidA :: (sid: *void, text: **u8) -> BOOL #foreign store_advapi32;
ConvertStringSecurityDescriptorToSecurityDescriptorA :: (
	text: *u8,
	revision: u32,
	descriptor: **void,
	bytes: *u32
) -> BOOL #foreign store_advapi32;

OpenProcessToken :: (process: HANDLE, access: u32, token: *HANDLE) -> BOOL #foreign store_advapi32;
GetTokenInformation :: (token: HANDLE, kind: u32, buffer: *void, size: u32, needed: *u32) -> BOOL #foreign store_advapi32;
GetSecurityInfo :: (
	file: HANDLE,
	kind: u32,
	information: u32,
	owner: **void,
	group: **void,
	dacl: **Store_Native_Acl,
	sacl: **Store_Native_Acl,
	descriptor: **void
) -> u32 #foreign store_advapi32;
GetSecurityDescriptorControl :: (descriptor: *void, control: *u16, revision: *u32) -> BOOL #foreign store_advapi32;
GetVolumeNameForVolumeMountPointW :: (mount_point: *u16, volume: *u16, count: u32) -> BOOL #foreign kernel32;
GetAce :: (acl: *Store_Native_Acl, index: u32, ace: **Store_Native_Access_Ace) -> BOOL #foreign store_advapi32;
EqualSid :: (first: *void, second: *void) -> BOOL #foreign store_advapi32;
IsWellKnownSid :: (sid: *void, kind: u32) -> BOOL #foreign store_advapi32;

store_acquire_owner_lock :: (trusted_root: HANDLE) -> (failure: Store_Lock_Failure, lock: HANDLE) {
	root_failure, root_identity := store_check_open_root(trusted_root);
	if root_failure != .NONE {
		return root_failure, INVALID_HANDLE_VALUE;
	}


	lock_name := u16.[#char "o", #char "w", #char "n", #char "e", #char "r", #char ".", #char "l", #char "o", #char "c", #char "k"];
	name_bytes := (lock_name.count * size_of(u16)).(u16);
	name := Store_Native_Name.{length = name_bytes, maximum_length = name_bytes, buffer = lock_name.data};
	attributes := Store_Native_Object_Attributes.{
		length = size_of(Store_Native_Object_Attributes),
		root = trusted_root,
		name = *name,
		flags = STORE_OBJ_CASE_INSENSITIVE | STORE_OBJ_DONT_REPARSE
	};

	lock: HANDLE;
	io_status: Store_Native_IO_Status;
	access := (FILE_GENERIC_READ | FILE_GENERIC_WRITE | STORE_SYNCHRONIZE).(u32);
	#if TEST_HOOKS {
		if test_store_open_attempt {
			test_store_open_attempt(trusted_root, lock_name, access, STORE_FILE_OPEN_IF, false);
		}
	}
	status := NtCreateFile(
		*lock,
		access,
		*attributes,
		*io_status,
		null,
		FILE_ATTRIBUTE_NORMAL,
		0,
		STORE_FILE_OPEN_IF,
		STORE_FILE_SYNCHRONOUS_IO_NONALERT | STORE_FILE_NON_DIRECTORY_FILE | STORE_FILE_OPEN_REPARSE_POINT,
		null,
		0
	);

	if status < 0 {
		if status.(u32, no_check) == STORE_STATUS_SHARING_VIOLATION {
			return .CONTENDED, INVALID_HANDLE_VALUE;
		}


		return .IO_ERROR, INVALID_HANDLE_VALUE;
	}


	file_failure, _ := store_open_file_size(lock);
	identity_ok, identity := store_open_file_identity(lock);
	if file_failure != .NONE || !identity_ok || identity.volume_serial != root_identity.volume_serial {
		CloseHandle(lock);
		if file_failure == .UNSAFE_FILE || (identity_ok && identity.volume_serial != root_identity.volume_serial) {
			return .UNSAFE_FILE, INVALID_HANDLE_VALUE;
		}


		return .IO_ERROR, INVALID_HANDLE_VALUE;
	}


	return .NONE, lock;
}

store_free_windows_head :: (head: *Store_Windows_Head, allocator: Allocator) {
	free(head.bytes.data,, allocator);
	free_store_wire_decoded(*head.record);
	head.* = {};
}

store_read_owned_record :: (
	root: *Store_Windows_Root,
	name: []u16,
	kind: Store_Wire_Kind,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (failure: Store_Read_Failure, head: Store_Windows_Head) {
	failure, bytes, identity := store_read_owned_bytes(root, name, limits, allocator);
	if failure != .NONE {
		return failure, {};
	}


	available := limits;
	available.transaction_bytes -= bytes.count.(u64);
	ok, decoded := decode_store_record(bytes.(string), kind, available, allocator, binding);
	if !ok {
		free(bytes.data,, allocator);
		return .UNSAFE_FILE, {};
	}


	return .NONE, {bytes, decoded, identity};
}

store_read_owned_bytes :: (
	root: *Store_Windows_Root,
	name: []u16,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (failure: Store_Read_Failure, bytes: []u8, identity: Store_File_Identity) {
	if !root.lock {
		return .UNSAFE_FILE, {}, {};
	}


	root_failure, identity := store_check_open_root(root.directory);
	if root_failure != .NONE || !store_same_file(identity, root.identity) {
		return .UNSAFE_FILE, {}, {};
	}


	status, file := store_open_relative_file(root.directory, name, FILE_GENERIC_READ | STORE_SYNCHRONIZE, STORE_FILE_OPEN, FILE_SHARE_READ);
	if status < 0 {
		if status.(u32, no_check) == STORE_STATUS_OBJECT_NAME_NOT_FOUND {
			return .NOT_FOUND, {}, {};
		}


		return .IO_ERROR, {}, {};
	}


	defer CloseHandle(file);

	identity_ok, head_identity := store_open_file_identity(file);
	if !identity_ok || head_identity.volume_serial != identity.volume_serial || !store_private_acl(file, false) {
		return .UNSAFE_FILE, {}, {};
	}


	read_failure, bytes := store_read_open_file(file, min(min(limits.file_bytes, limits.manifest_bytes), limits.transaction_bytes), allocator);
	if read_failure != .NONE {
		return read_failure, {}, {};
	}


	return .NONE, bytes, head_identity;
}

store_read_owned_head :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (failure: Store_Read_Failure, head: Store_Windows_Head) {
	name := u16.[#char "h", #char "e", #char "a", #char "d", #char ".", #char "t", #char "x", #char "t"];
	failure, head := store_read_owned_record(root, name, .HEAD, binding, limits, allocator);
	return failure, head;
}

store_read_committed_manifest :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> (failure: Store_Read_Failure, manifest: Store_Wire_Decoded) {
	head_failure, head := store_read_owned_head(root, binding, limits, allocator);
	if head_failure != .NONE {
		return head_failure, {};
	}


	defer store_free_windows_head(*head, allocator);

	failure, manifest := store_read_manifest_for_head(root, head.record.values, binding, limits, allocator);
	if failure != .NONE {
		return failure, {};
	}


	available := limits;
	if (
		!store_reserve_decoded_bytes(*available, *head.record, head.bytes.count.(u64))
		|| !store_reserve_decoded_bytes(*available, *manifest)
	) {
		free_store_wire_decoded(*manifest);
		return .INVALID_SIZE, {};
	}


	graph_failure := store_check_manifest_graph(root, manifest.values, binding, available, allocator);
	if graph_failure != .NONE {
		free_store_wire_decoded(*manifest);
		return graph_failure, {};
	}


	return .NONE, manifest;
}

store_reserve_decoded_bytes :: (limits: *Store_Wire_Limits, record: *Store_Wire_Decoded, wire_bytes: u64 = 0) -> bool {
	values_bytes := record.values.count.(u64) * size_of(Store_Wire_Value).(u64);
	for u64.[wire_bytes, values_bytes, record.backing.count.(u64)] {
		if it > limits.transaction_bytes {
			return false;
		}


		limits.transaction_bytes -= it;
	}


	return true;
}

store_check_manifest_graph :: (
	root: *Store_Windows_Root,
	manifest: []Store_Wire_Value,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> Store_Read_Failure {
	previous: Store_Wire_Decoded;
	defer {
		if previous.values.count {
			free_store_wire_decoded(*previous);
		}
	}

	cursor := 13;
	for 0..manifest[12].number.(s64) - 1 {
		available := limits;
		if !store_reserve_decoded_bytes(*available, *previous) {
			return .INVALID_SIZE;
		}


		key: Digest_128;
		memcpy(key.bytes.data, manifest[cursor + 3].bytes.data, key.bytes.count);
		failure, document := store_read_blob_record(root, key, .DOCUMENT, manifest[cursor + 4].number, available, binding, allocator);
		if failure != .NONE {
			return failure;
		}


		available = limits;
		if !store_reserve_decoded_bytes(*available, *document) {
			free_store_wire_decoded(*document);
			return .INVALID_SIZE;
		}


		if previous.values.count {
			ordered := store_document_order_valid(previous.values[1].bytes, document.values[1].bytes);
			free_store_wire_decoded(*previous);
			if !ordered {
				free_store_wire_decoded(*document);
				return .UNSAFE_FILE;
			}
		}

		previous = document;
		document_failure := store_check_document_graph(root, document.values, binding, available, allocator);
		if document_failure != .NONE {
			return document_failure;
		}


		cursor += 5;
	}

	if previous.values.count {
		free_store_wire_decoded(*previous);
	}


	history_count := manifest[cursor].number.(s64);
	cursor += 1;
	for 0..history_count - 1 {
		failure := store_check_source_context(root, manifest, cursor + 2, binding, limits, allocator);
		if failure != .NONE {
			return failure;
		}


		cursor += 14;
	}


	return .NONE;
}

store_free_marks :: (marks: *Store_Blob_Marks) {
	free(marks.keys.data,, marks.allocator);
	marks.* = {};
}

store_mark_reference :: (marks: *Store_Blob_Marks, values: []Store_Wire_Value, cursor: s64) {
	assert(marks.count < marks.keys.count);
	marks.keys[marks.count] = store_reference_key(values, cursor);
	marks.count += 1;
}

store_mark_source_reference :: (marks: *Store_Blob_Marks, values: []Store_Wire_Value, cursor: s64, sources: *Store_Source_References) {
	store_mark_reference(marks, values, cursor);
	if sources {
		assert(sources.count < sources.entries.count);
		sources.entries[sources.count] = {marks.keys[marks.count - 1], values[cursor + 4].number};
		sources.count += 1;
	}
}

store_reference_key :: (values: []Store_Wire_Value, cursor: s64) -> Digest_128 {
	key: Digest_128;
	memcpy(key.bytes.data, values[cursor + 3].bytes.data, key.bytes.count);
	return key;
}

store_compare_blob_keys :: (left: Digest_128, right: Digest_128) -> s32 {
	return memcmp(left.bytes.data, right.bytes.data, left.bytes.count);
}

store_blob_marked :: (marks: *Store_Blob_Marks, key: Digest_128) -> bool {
	first: s64;
	end := marks.count;
	while first < end {
		middle := first + (end - first) / 2;
		order := store_compare_blob_keys(marks.keys[middle], key);
		if !order {
			return true;
		}
		if order < 0 {
			first = middle + 1;
		} else {
			end = middle;
		}
	}

	return false;
}

store_mark_committed :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator,
	represented_source_bytes: *u64 = null
) -> (failure: Store_Read_Failure, marks: Store_Blob_Marks, manifest_key: Digest_128) {
	if root.pending.proposal.count {
		return .UNSAFE_FILE, {}, {};
	}


	failure, manifest := store_read_committed_manifest(root, binding, limits, allocator);
	if failure != .NONE {
		return failure, {}, {};
	}


	defer free_store_wire_decoded(*manifest);

	values := manifest.values;
	documents := values[12].number.(s64);
	history := 13 + 5 * documents;
	histories := values[history].number.(s64);
	if documents > (S64_MAX - 2) / 6 || histories > (S64_MAX - 2 - 6 * documents) / 2 {
		return .INVALID_SIZE, {}, {};
	}


	capacity := 2 + 6 * documents + 2 * histories;
	available := limits;
	if !store_reserve_decoded_bytes(*available, *manifest) || !store_charge_intent_items(*available, capacity, size_of(Digest_128)) {
		return .INVALID_SIZE, {}, {};
	}


	allocated, keys := try_output_array(allocator, capacity, Digest_128);
	if !allocated {
		return .OUT_OF_MEMORY, {}, {};
	}


	marks := Store_Blob_Marks.{keys, 1, allocator};
	marks.keys[0] = manifest.blob_key;
	complete := false;
	defer {
		if !complete {
			store_free_marks(*marks);
		}
	}

	source_storage: Store_Source_References;
	sources: *Store_Source_References;
	defer {
		if source_storage.entries.count {
			free(source_storage.entries.data,, allocator);
		}
	}

	if represented_source_bytes {
		source_capacity := 2 * documents + histories;
		if !store_charge_intent_items(*available, source_capacity, size_of(Store_Source_Reference)) {
			return .INVALID_SIZE, {}, {};
		}


		if source_capacity {
			source_ok: bool;
			source_ok, source_storage.entries = try_output_array(allocator, source_capacity, Store_Source_Reference);
			if !source_ok {
				return .OUT_OF_MEMORY, {}, {};
			}
		}


		sources = *source_storage;
	}

	store_mark_reference(*marks, values, 2);
	for index: 0..documents - 1 {
		cursor := 13 + 5 * index;
		store_mark_reference(*marks, values, cursor);
		failure := store_mark_document(root, *marks, values, cursor, binding, available, allocator, sources);
		if failure != .NONE {
			return failure, {}, {};
		}
	}

	for index: 0..histories - 1 {
		cursor := history + 3 + 14 * index;
		store_mark_source_reference(*marks, values, cursor, sources);
		store_mark_reference(*marks, values, cursor + 5);
	}

	if sources {
		failure, source_bytes := store_measure_source_references(root, sources, binding, available, allocator);
		if failure != .NONE {
			return failure, {}, {};
		}


		represented_source_bytes.* = source_bytes;
	}


	quick_sort(([]Digest_128).{marks.count, marks.keys.data}, store_compare_blob_keys);
	complete = true;
	return .NONE, marks, manifest.blob_key;
}

store_measure_source_references :: (
	root: *Store_Windows_Root,
	sources: *Store_Source_References,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (failure: Store_Read_Failure, bytes: u64) {
	entries := ([]Store_Source_Reference).{sources.count, sources.entries.data};
	quick_sort(
		entries,
		(left: Store_Source_Reference, right: Store_Source_Reference) -> s32 {
			return store_compare_blob_keys(left.key, right.key);
		}
	);
	total: u64;
	for entries {
		if it_index && !store_compare_blob_keys(it.key, entries[it_index - 1].key) {
			continue;
		}


		failure, source := store_read_blob_record(root, it.key, .SOURCE, it.wire_bytes, limits, binding, allocator);
		if failure != .NONE {
			return failure, 0;
		}


		length := source.values[2].bytes.count.(u64);
		free_store_wire_decoded(*source);
		if length > U64_MAX - total {
			return .INVALID_SIZE, 0;
		}


		total += length;
	}


	return .NONE, total;
}

store_mark_document :: (
	root: *Store_Windows_Root,
	marks: *Store_Blob_Marks,
	manifest: []Store_Wire_Value,
	reference: s64,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator,
	sources: *Store_Source_References
) -> Store_Read_Failure {
	failure, document := store_read_reference(root, manifest, reference, .DOCUMENT, binding, limits, allocator);
	if failure != .NONE {
		return failure;
	}

	defer free_store_wire_decoded(*document);

	values := document.values;
	cursor := 7;
	if !stored_stamp_matches(values, *cursor) {
		return .UNSAFE_FILE;
	}


	state := values[cursor].number;
	cursor += 1;
	if state == 2 {
		store_mark_source_reference(marks, values, cursor, sources);
		cursor += 5;
	}
	if state {
		store_mark_reference(marks, values, cursor);
		cursor += 5;
		if !stored_observation_matches(values, *cursor, binding) {
			return .UNSAFE_FILE;
		}
	}

	if !values[cursor].number {
		return .NONE;
	}


	cursor += 1;
	if !stored_stamp_matches(values, *cursor) {
		return .UNSAFE_FILE;
	}


	available := limits;
	if !store_reserve_decoded_bytes(*available, *document) {
		return .INVALID_SIZE;
	}


	store_mark_reference(marks, values, cursor);
	candidate_failure, candidate := store_read_reference(root, values, cursor, .RECOVERY, binding, available, allocator);
	if candidate_failure != .NONE {
		return candidate_failure;
	}

	defer free_store_wire_decoded(*candidate);

	store_mark_source_reference(marks, candidate.values, 3, sources);
	store_mark_reference(marks, candidate.values, 8);
	return .NONE;
}

store_free_intent_merge :: (merge: *Store_Intent_Merge) {
	for * merge.edits {
		free_store_intent_artifacts(it);
	}

	free(merge.edits.data,, merge.allocator);
	free(merge.references.data,, merge.allocator);
	merge.* = {};
}

store_merge_intent :: (
	root: *Store_Windows_Root,
	intent: *Store_Intent,
	manifest: []Store_Wire_Value,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> (ok: bool, merge: Store_Intent_Merge) {
	old_count := manifest[12].number.(s64);
	changed_count: s64;
	for intent.documents {
		if it.changes {
			changed_count += 1;
		}
	}

	if old_count > S64_MAX - changed_count {
		return false, {};
	}


	capacity := old_count + changed_count;
	available := limits;
	if (
		!store_charge_intent_items(*available, changed_count, size_of(*Store_Intent_Document))
		|| !store_charge_intent_items(*available, changed_count, size_of(Store_Intent_Artifacts))
		|| !store_charge_intent_items(*available, capacity, size_of(Store_Intent_Document_Ref))
	) {
		return false, {};
	}


	changed_ok, changed := try_output_array(allocator, changed_count, *Store_Intent_Document);
	if !changed_ok {
		return false, {};
	}


	defer free(changed.data,, allocator);

	changed_cursor: s64;
	for * intent.documents {
		if it.changes {
			changed[changed_cursor] = it;
			changed_cursor += 1;
		}
	}

	quick_sort(changed, store_compare_intent_documents);
	for index: 1..changed.count - 1 {
		if !store_document_order_valid(changed[index - 1].identity, changed[index].identity) {
			return false, {};
		}
	}


	refs_ok, refs := try_output_array(allocator, capacity, Store_Intent_Document_Ref);
	if !refs_ok {
		return false, {};
	}


	edits_ok, edits := try_output_array(allocator, changed_count, Store_Intent_Artifacts);
	if !edits_ok {
		free(refs.data,, allocator);
		return false, {};
	}


	for * edits {
		it.* = {};
	}

	merge := Store_Intent_Merge.{references = refs, edits = edits, allocator = allocator};
	complete := false;
	defer {
		if !complete {
			store_free_intent_merge(*merge);
		}
	}

	changed_cursor = 0;
	for index: 0..old_count - 1 {
		cursor := 13 + 5 * index;
		failure, previous := store_read_reference(root, manifest, cursor, .DOCUMENT, binding, available, allocator);
		if failure != .NONE {
			return false, {};
		}


		defer free_store_wire_decoded(*previous);

		working := available;
		if !store_reserve_decoded_bytes(*working, *previous) {
			return false, {};
		}


		retained_before := merge.bytes;
		identity := previous.values[1].bytes;
		while changed_cursor < changed.count && compare_canonical(changed[changed_cursor].identity, identity) < 0 {
			if !store_merge_append_edit(*merge, changed_cursor, intent, changed[changed_cursor], [], binding, *working, allocator) {
				return false, {};
			}


			changed_cursor += 1;
		}


		if changed_cursor < changed.count && bytes_equal(changed[changed_cursor].identity, identity) {
			if !store_merge_append_edit(*merge, changed_cursor, intent, changed[changed_cursor], previous.values, binding, *working, allocator) {
				return false, {};
			}


			changed_cursor += 1;
		} else {
			key: Digest_128;
			memcpy(key.bytes.data, manifest[cursor + 3].bytes.data, key.bytes.count);
			merge.references[merge.count] = {key, manifest[cursor + 4].number};
			merge.count += 1;
		}


		available.transaction_bytes -= merge.bytes - retained_before;
	}


	while changed_cursor < changed.count {
		if !store_merge_append_edit(*merge, changed_cursor, intent, changed[changed_cursor], [], binding, *available, allocator) {
			return false, {};
		}


		changed_cursor += 1;
	}


	if merge.count.(u64) > limits.elements {
		return false, {};
	}


	merge.references.count = merge.count;
	complete = true;
	return true, merge;
}

store_charge_intent_items :: (limits: *Store_Wire_Limits, count: s64, size: u64) -> bool {
	if count.(u64) > limits.transaction_bytes / size {
		return false;
	}


	limits.transaction_bytes -= count.(u64) * size;
	return true;
}

store_compare_intent_documents :: (left: *Store_Intent_Document, right: *Store_Intent_Document) -> s64 {
	return compare_canonical(left.identity, right.identity);
}

store_merge_append_edit :: (
	merge: *Store_Intent_Merge,
	index: s64,
	intent: *Store_Intent,
	document: *Store_Intent_Document,
	previous: []Store_Wire_Value,
	binding: *Store_Record_Binding,
	limits: *Store_Wire_Limits,
	allocator: Allocator
) -> bool {
	preserved_disk, preserved_recovery: []Store_Wire_Value;
	if previous.count {
		DISK_START :: 6;

		path_fields: [2][]u8;
		parsed, path := parse_key_into(previous[4].bytes, path_fields);
		encoding := ifx document.path.encoding == .POSIX_BYTES then POSIX_BYTES else WINDOWS_UTF16LE;
		if (
			!parsed || path.fields.count != 2 || !bytes_equal(path_fields[0], xx encoding)
			|| !bytes_equal(path_fields[1], document.path.code_units) || previous[5].number != document.policy_version
		) {
			return false;
		}


		cursor := DISK_START + 1;
		if !stored_stamp_matches(previous, *cursor) {
			return false;
		}


		state := previous[cursor].number;
		cursor += 1;
		if state {
			cursor += ifx state == 2 then 10 else 5;
			if !stored_observation_matches(previous, *cursor, binding) {
				return false;
			}
		}


		if !(document.changes & .DISK) {
			preserved_disk = {cursor - DISK_START, previous.data + DISK_START};
		}

		if !(document.changes & .RECOVERY) {
			preserved_recovery = {previous.count - cursor, previous.data + cursor};
		}
	}


	encoded, artifacts := encode_store_intent_document(intent, document, binding, limits.*, preserved_disk, preserved_recovery, allocator);
	if !encoded {
		return false;
	}


	merge.edits[index] = artifacts;
	for 0..artifacts.count - 1 {
		bytes := artifacts.items[it].text.count.(u64);
		limits.transaction_bytes -= bytes;
		merge.bytes += bytes;
	}

	last := artifacts.items[artifacts.count - 1];
	merge.references[merge.count] = {last.key, last.text.count.(u64)};
	merge.count += 1;
	return true;
}

store_read_reference :: (
	root: *Store_Windows_Root,
	values: []Store_Wire_Value,
	cursor: s64,
	kind: Store_Wire_Kind,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (failure: Store_Read_Failure, record: Store_Wire_Decoded) {
	key := store_reference_key(values, cursor);
	failure, record := store_read_blob_record(root, key, kind, values[cursor + 4].number, limits, binding, allocator);
	return failure, record;
}

store_check_reference :: (
	root: *Store_Windows_Root,
	values: []Store_Wire_Value,
	cursor: s64,
	kind: Store_Wire_Kind,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> Store_Read_Failure {
	failure, record := store_read_reference(root, values, cursor, kind, binding, limits, allocator);
	if failure == .NONE {
		free_store_wire_decoded(*record);
	}

	return failure;
}

store_read_recovery :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	expected: *Document_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> (failure: Store_Read_Failure, recovery: Store_Owned_Recovery) {
	if expected.provider_policy_version != binding.document_policy_version || !expected.document.count {
		return .NOT_FOUND, {};
	}


	failure, manifest := store_read_committed_manifest(root, binding, limits, allocator);
	if failure != .NONE {
		return failure, {};
	}


	defer free_store_wire_decoded(*manifest);

	available := limits;
	if !store_reserve_decoded_bytes(*available, *manifest) {
		return .INVALID_SIZE, {};
	}


	for index: 0..manifest.values[12].number.(s64) - 1 {
		failure, document := store_read_reference(root, manifest.values, 13 + 5 * index, .DOCUMENT, binding, available, allocator);
		if failure != .NONE {
			return failure, {};
		}


		defer free_store_wire_decoded(*document);

		order := compare_canonical(document.values[1].bytes, expected.document);
		if order < 0 {
			continue;
		}


		if order > 0 {
			break;
		}


		path_fields: [2][]u8;
		path_ok, _ := parse_key_into(document.values[4].bytes, path_fields);
		encoding := ifx expected.absolute_path.encoding == .POSIX_BYTES then POSIX_BYTES else WINDOWS_UTF16LE;
		if (
			!path_ok || !bytes_equal(path_fields[0], xx encoding)
			|| !bytes_equal(path_fields[1], expected.absolute_path.code_units)
		) {
			return .NOT_FOUND, {};
		}


		cursor := 7;
		if !stored_stamp_matches(document.values, *cursor) {
			return .UNSAFE_FILE, {};
		}


		state := document.values[cursor].number;
		cursor += 1;
		if state {
			cursor += ifx state == 2 then 10 else 5;
			if !stored_observation_matches(document.values, *cursor, binding) {
				return .UNSAFE_FILE, {};
			}
		}


		if !document.values[cursor].number {
			return .NOT_FOUND, {};
		}


		cursor += 1;
		if !stored_stamp_matches(document.values, *cursor) {
			return .UNSAFE_FILE, {};
		}


		if !store_reserve_decoded_bytes(*available, *document) {
			return .INVALID_SIZE, {};
		}


		recovery: Store_Owned_Recovery;
		complete := false;
		defer {
			if !complete {
				store_free_recovery(*recovery);
			}
		}

		failure, recovery.candidate = store_read_reference(root, document.values, cursor, .RECOVERY, binding, available, allocator);
		if failure != .NONE {
			return failure, {};
		}


		if !store_reserve_decoded_bytes(*available, *recovery.candidate) {
			return .INVALID_SIZE, {};
		}


		failure, recovery.source = store_read_reference(root, recovery.candidate.values, 3, .SOURCE, binding, available, allocator);
		if failure != .NONE {
			return failure, {};
		}


		if !store_reserve_decoded_bytes(*available, *recovery.source) {
			return .INVALID_SIZE, {};
		}


		failure, recovery.source_context = store_read_reference(root, recovery.candidate.values, 8, .CONTEXT, binding, available, allocator);
		if failure != .NONE {
			return failure, {};
		}


		complete = true;
		return .NONE, recovery;
	}


	return .NOT_FOUND, {};
}

store_check_source_context :: (
	root: *Store_Windows_Root,
	values: []Store_Wire_Value,
	cursor: s64,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> Store_Read_Failure {
	failure := store_check_reference(root, values, cursor, .SOURCE, binding, limits, allocator);
	if failure != .NONE {
		return failure;
	}


	return store_check_reference(root, values, cursor + 5, .CONTEXT, binding, limits, allocator);
}

store_check_document_graph :: (
	root: *Store_Windows_Root,
	values: []Store_Wire_Value,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> Store_Read_Failure {
	cursor := 7;
	if !stored_stamp_matches(values, *cursor) {
		return .UNSAFE_FILE;
	}


	state := values[cursor].number;
	cursor += 1;
	if state {
		failure := ifx state == 2
			then store_check_source_context(root, values, cursor, binding, limits, allocator)
			else store_check_reference(root, values, cursor, .CONTEXT, binding, limits, allocator);
		if failure != .NONE {
			return failure;
		}


		cursor += ifx state == 2 then 10 else 5;
		if !stored_observation_matches(values, *cursor, binding) {
			return .UNSAFE_FILE;
		}
	}

	if !values[cursor].number {
		return .NONE;
	}


	cursor += 1;
	stamp := cursor;
	if !stored_stamp_matches(values, *cursor) {
		return .UNSAFE_FILE;
	}


	failure, recovery := store_read_reference(root, values, cursor, .RECOVERY, binding, limits, allocator);
	if failure != .NONE {
		return failure;
	}


	defer free_store_wire_decoded(*recovery);

	if !bytes_equal(values[1].bytes, recovery.values[2].bytes) {
		return .UNSAFE_FILE;
	}


	recovery_stamp := 14;
	recovery_end := recovery_stamp;
	if !stored_stamp_matches(recovery.values, *recovery_end) || recovery_end - recovery_stamp != cursor - stamp {
		return .UNSAFE_FILE;
	}


	for stamp..cursor - 1 {
		actual := recovery.values[recovery_stamp + it - stamp];
		expected := values[it];
		if actual.type != expected.type || actual.number != expected.number || !bytes_equal(actual.bytes, expected.bytes) {
			return .UNSAFE_FILE;
		}
	}


	available := limits;
	if !store_reserve_decoded_bytes(*available, *recovery) {
		return .INVALID_SIZE;
	}


	return store_check_source_context(root, recovery.values, 3, binding, available, allocator);
}

store_read_manifest_for_head :: (
	root: *Store_Windows_Root,
	values: []Store_Wire_Value,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (failure: Store_Read_Failure, manifest: Store_Wire_Decoded) {
	key: Digest_128;
	memcpy(key.bytes.data, values[7].bytes.data, key.bytes.count);
	failure, manifest := store_read_blob_record(root, key, .MANIFEST, values[8].number, limits, binding, allocator);
	if failure != .NONE {
		return failure, {};
	}


	if !bytes_equal(values[2].bytes, manifest.values[7].bytes) {
		free_store_wire_decoded(*manifest);
		return .UNSAFE_FILE, {};
	}


	descriptor_failure := store_check_committed_descriptor(root, manifest.values, binding, limits, allocator);
	if descriptor_failure != .NONE {
		free_store_wire_decoded(*manifest);
		return descriptor_failure, {};
	}


	return .NONE, manifest;
}

store_compare_source_proposal :: (
	root: *Store_Windows_Root,
	head_text: string,
	manifest_text: string,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	writer_epoch: u64,
	authorised_takeover: bool,
	allocator: Allocator = context.allocator
) -> (order: Store_Commit_Order, predecessor: Store_File_Identity) {
	head_failure, head := store_read_owned_head(root, binding, limits, allocator);
	if head_failure != .NONE {
		return .INVALID, {};
	}


	defer store_free_windows_head(*head, allocator);

	manifest_failure, manifest := store_read_manifest_for_head(root, head.record.values, binding, limits, allocator);
	if manifest_failure != .NONE {
		return .INVALID, {};
	}


	defer free_store_wire_decoded(*manifest);

	next_head_ok, next_head := decode_store_record(head_text, .HEAD, limits, allocator, binding);
	if !next_head_ok {
		return .INVALID, {};
	}


	defer free_store_wire_decoded(*next_head);

	next_manifest_ok, next_manifest := decode_store_record(manifest_text, .MANIFEST, limits, allocator, binding);
	if !next_manifest_ok {
		return .INVALID, {};
	}


	defer free_store_wire_decoded(*next_manifest);

	manifest_ref := ([]Store_Wire_Value).{5, next_head.values.data + 4};
	if (
		!store_reference_matches(manifest_ref, .MANIFEST, manifest_text.count.(u64), next_manifest.blob_key)
		|| !bytes_equal(next_head.values[2].bytes, next_manifest.values[7].bytes)
		|| !bytes_equal(manifest.values[5].bytes, next_manifest.values[5].bytes)
		|| manifest.values[6].number != next_manifest.values[6].number
	) {
		return .INVALID, {};
	}


	current := store_source_commit_snapshot(head.bytes, head.record.values, *manifest);
	proposal := store_source_commit_snapshot(xx head_text, next_head.values, *next_manifest);
	order := store_source_commit_order(current, proposal, writer_epoch, authorised_takeover);
	if order == .READY || order == .ALREADY_COMMITTED {
		available := limits;
		if (
			!store_reserve_decoded_bytes(*available, *head.record, head.bytes.count.(u64))
			|| !store_reserve_decoded_bytes(*available, *manifest)
			|| !store_reserve_decoded_bytes(*available, *next_head, head_text.count.(u64))
			|| !store_reserve_decoded_bytes(*available, *next_manifest, manifest_text.count.(u64))
			|| store_check_manifest_graph(root, manifest.values, binding, available, allocator) != .NONE
			|| (order == .READY && store_check_manifest_graph(root, next_manifest.values, binding, available, allocator) != .NONE)
		) {
			return .INVALID, {};
		}
	}


	return order, head.identity;
}

store_source_commit_snapshot :: (head_bytes: []u8, head: []Store_Wire_Value, manifest: *Store_Wire_Decoded) -> Store_Source_Commit {
	values := manifest.values;
	return .{
		commit = head[2].bytes,
		predecessor = values[8].bytes,
		head = head_bytes,
		manifest = manifest.blob_key,
		frontier = values[11].bytes,
		generation = head[3].number,
		writer_epoch = values[9].number,
		sequence = values[10].number
	};
}

store_commit_intent :: (
	root: *Store_Windows_Root,
	intent: *Store_Intent,
	commit_nonce: u64,
	binding: *Store_Record_Binding,
	limits: Store_Limits,
	authorised_takeover: bool,
	allocator: Allocator = context.allocator,
	allow_oversized := false
) -> Store_Source_Publication {
	if root.pending.proposal.count {
		return .UNCERTAIN;
	}


	if !root.lock || !intent.writer_epoch || !intent.sequence || !commit_nonce {
		return .REJECTED;
	}


	available := limits.wire;
	if (
		!store_charge_intent_items(*available, intent.documents.count, size_of(Store_Intent_Document))
		|| !store_charge_intent_items(*available, intent.backing.count, 1)
	) {
		return .TECHNICAL_PRESSURE;
	}


	publication_limits := available;
	head_failure, head := store_read_owned_head(root, binding, available, allocator);
	if head_failure != .NONE {
		return .IO_ERROR;
	}


	defer store_free_windows_head(*head, allocator);

	if !store_reserve_decoded_bytes(*available, *head.record, head.bytes.count.(u64)) {
		return .TECHNICAL_PRESSURE;
	}


	manifest_failure, manifest := store_read_manifest_for_head(root, head.record.values, binding, available, allocator);
	if manifest_failure != .NONE {
		return .IO_ERROR;
	}


	defer free_store_wire_decoded(*manifest);

	if !store_reserve_decoded_bytes(*available, *manifest) {
		return .TECHNICAL_PRESSURE;
	}


	current_epoch := manifest.values[9].number;
	if (
		intent.writer_epoch < current_epoch
		|| (intent.writer_epoch > current_epoch && !authorised_takeover)
		|| (intent.writer_epoch == current_epoch && intent.sequence <= manifest.values[10].number)
	) {
		return .REJECTED;
	}


	if store_check_manifest_graph(root, manifest.values, binding, available, allocator) != .NONE {
		return .IO_ERROR;
	}


	merged, merge := store_merge_intent(root, intent, manifest.values, binding, available, allocator);
	if !merged {
		return .REJECTED;
	}


	defer store_free_intent_merge(*merge);

	if (
		!store_charge_intent_items(*available, merge.edits.count, size_of(Store_Intent_Artifacts))
		|| !store_charge_intent_items(*available, manifest.values[12].number.(s64) + merge.edits.count, size_of(Store_Intent_Document_Ref))
		|| !store_charge_intent_items(*available, merge.bytes.(s64), 1)
	) {
		return .TECHNICAL_PRESSURE;
	}


	encoded, proposal := encode_store_intent_successor(intent, manifest.values, head.record.values[3].number, commit_nonce, merge.references, binding, available, allocator);
	if !encoded {
		return .REJECTED;
	}


	defer free_store_intent_successor(*proposal);

	scan_limits := limits;
	technical: Store_Limits;
	scan_limits.disk_bytes = technical.disk_bytes;
	scan_limits.files = technical.files;
	measured, usage := store_measure_usage(root, scan_limits);
	if !measured {
		return .IO_ERROR;
	}


	if !store_reserve_intent_disk(*usage, scan_limits, *merge, *proposal) {
		return .TECHNICAL_PRESSURE;
	}


	oversized := false;
	if !store_reserve_intent_disk(*usage, limits, *merge, *proposal) {
		byte_exception := limits;
		byte_exception.disk_bytes = technical.disk_bytes;
		if (
			!allow_oversized || !limits.disk_bytes || usage.bytes > limits.disk_bytes
			|| !store_reserve_intent_disk(*usage, byte_exception, *merge, *proposal)
		) {
			return .PRESSURE;
		}


		oversized = true;
	}


	if !store_install_intent_artifacts(root, intent, *merge) {
		return .IO_ERROR;
	}


	store_free_intent_merge(*merge);
	free_store_wire_decoded(*manifest);
	store_free_windows_head(*head, allocator);
	outcome := store_publish_source_proposal(root, proposal.head, proposal.manifest, binding, publication_limits, intent.writer_epoch, authorised_takeover, allocator);
	if oversized && outcome == .COMMITTED {
		return .COMMITTED_OVERSIZED;
	}


	return ifx oversized && outcome == .UNCERTAIN
		then .UNCERTAIN_OVERSIZED
		else outcome;
}

store_reserve_intent_disk :: (usage: *Store_Usage, limits: Store_Limits, merge: *Store_Intent_Merge, proposal: *Store_Intent_Successor) -> bool {
	if usage.bytes > limits.disk_bytes || usage.files > limits.files {
		return false;
	}


	bytes := limits.disk_bytes - usage.bytes;
	files := limits.files - usage.files;
	for u64.[merge.bytes, proposal.manifest.count.(u64), proposal.head.count.(u64)] {
		if it > bytes {
			return false;
		}


		bytes -= it;
	}


	if files < 2 {
		return false;
	}


	files -= 2;
	for merge.edits {
		if it.count.(u64) > files {
			return false;
		}


		files -= it.count.(u64);
	}


	return true;
}

store_install_intent_artifacts :: (root: *Store_Windows_Root, intent: *Store_Intent, merge: *Store_Intent_Merge) -> bool {
	staging_failure, staging, _ := store_open_directory(root.directory, root.identity, .STAGING, false);
	if staging_failure != .NONE {
		return false;
	}


	defer CloseHandle(staging);

	if !store_private_acl(staging, false) {
		return false;
	}


	blob_failure, blobs, identity := store_open_directory(root.directory, root.identity, .BLOBS, false);
	if blob_failure != .NONE {
		return false;
	}


	defer CloseHandle(blobs);

	if !store_private_acl(blobs, false) {
		return false;
	}


	ordinal: u64 = 3;
	for edit: merge.edits {
		for index: 0..edit.count - 1 {
			artifact := edit.items[index];
			if !store_stage_manifest_blob(staging, blobs, identity, intent.writer_epoch, intent.sequence, ordinal, artifact.text, artifact.key) {
				return false;
			}


			ordinal += 1;
		}
	}

	return true;
}

store_publish_source_proposal :: (
	root: *Store_Windows_Root,
	head_text: string,
	manifest_text: string,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	writer_epoch: u64,
	authorised_takeover: bool,
	allocator: Allocator = context.allocator
) -> Store_Source_Publication {
	if root.pending.proposal.count {
		return .UNCERTAIN;
	}


	order, expected := store_compare_source_proposal(root, head_text, manifest_text, binding, limits, writer_epoch, authorised_takeover, allocator);
	if order == .ALREADY_COMMITTED {
		return .ALREADY_COMMITTED;
	}


	if order != .READY {
		return .REJECTED;
	}


	head_failure, predecessor := store_read_owned_head(root, binding, limits, allocator);
	if head_failure != .NONE {
		return .IO_ERROR;
	}


	defer store_free_windows_head(*predecessor, allocator);

	if !store_same_file(predecessor.identity, expected) {
		return .REJECTED;
	}


	manifest_ok, manifest := decode_store_record(manifest_text, .MANIFEST, limits, allocator, binding);
	if !manifest_ok {
		return .REJECTED;
	}


	defer free_store_wire_decoded(*manifest);

	return store_install_prepared_head(
		root, *predecessor, head_text, manifest_text, manifest.blob_key, binding, limits,
		writer_epoch, manifest.values[10].number, allocator
	);
}

store_install_prepared_head :: (
	root: *Store_Windows_Root,
	predecessor: *Store_Windows_Head,
	head_text: string,
	manifest_text: string,
	manifest_key: Digest_128,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	writer_epoch: u64,
	sequence: u64,
	allocator: Allocator
) -> Store_Source_Publication {
	staging_failure, staging, _ := store_open_directory(root.directory, root.identity, .STAGING, false);
	if staging_failure != .NONE {
		return .IO_ERROR;
	}


	defer CloseHandle(staging);

	if !store_private_acl(staging, false) {
		return .IO_ERROR;
	}


	blob_failure, blobs, identity := store_open_directory(root.directory, root.identity, .BLOBS, false);
	if blob_failure != .NONE {
		return .IO_ERROR;
	}


	defer CloseHandle(blobs);

	if !store_private_acl(blobs, false) {
		return .IO_ERROR;
	}


	if !store_stage_manifest_blob(staging, blobs, identity, writer_epoch, sequence, 1, manifest_text, manifest_key) {
		return .IO_ERROR;
	}


	stage_failure, staged := store_write_staging(staging, writer_epoch, sequence, 2, xx head_text, limits.manifest_bytes);
	if stage_failure != .NONE {
		return .IO_ERROR;
	}
	#if TEST_HOOKS {
		if test_store_publication_checkpoint {
			test_store_publication_checkpoint(.STAGED, sequence, 2);
		}
	}


	evidence_ok, evidence := try_output_bytes(allocator, xx head_text);
	if !evidence_ok {
		store_discard_staging(staging, writer_epoch, sequence, 2, staged);
		return .IO_ERROR;
	}


	defer free(evidence.data,, allocator);

	publication := store_publish_head(staging, root.directory, writer_epoch, sequence, 2, staged, *predecessor.identity);
	#if TEST_HOOKS {
		if publication == .NONE && test_store_report_uncertain_after_replace && test_store_report_uncertain_after_replace(sequence) {
			publication = .UNCERTAIN;
		}
	}
	if publication == .NONE {
		#if TEST_HOOKS {
			if test_store_publication_checkpoint {
				test_store_publication_checkpoint(.HEAD_REPLACED, sequence, 2);
			}
		}
		return .COMMITTED;
	}


	if publication == .UNCERTAIN {
		observed := store_reconcile_head(root, xx head_text, predecessor.bytes, binding, limits, allocator);
		if observed == .PROPOSAL {
			return .COMMITTED;
		}


		if observed != .PREDECESSOR {
			root.pending = {evidence, predecessor.bytes, allocator, writer_epoch, sequence, 2, staged};
			evidence = {};
			predecessor.bytes = {};
			return .UNCERTAIN;
		}
	}


	store_discard_staging(staging, writer_epoch, sequence, 2, staged);
	return .IO_ERROR;
}

store_discard_staging :: (staging: HANDLE, epoch: u64, sequence: u64, ordinal: u64, expected: Store_File_Identity) {
	name := store_staging_filename(epoch, sequence, ordinal);
	status, file := store_open_relative_file(staging, name, STORE_STAGING_ACCESS, STORE_FILE_OPEN);
	if status < 0 {
		return;
	}


	defer CloseHandle(file);

	ok, identity := store_open_file_identity(file);
	if ok && store_same_file(identity, expected) {
		delete_file: BOOL = 1;
		#if TEST_HOOKS {
			if test_store_staging_attempt {
				test_store_staging_attempt(.DISCARD, staging, name, 0);
			}
		}
		SetFileInformationByHandle(file, .FileDispositionInfo, *delete_file, size_of(BOOL));
	}
}

store_check_committed_descriptor :: (
	root: *Store_Windows_Root,
	manifest: []Store_Wire_Value,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> Store_Read_Failure {
	name := u16.[#char "d", #char "e", #char "s", #char "c", #char "r", #char "i", #char "p", #char "t", #char "o", #char "r", #char ".", #char "t", #char "x", #char "t"];
	failure, descriptor := store_read_owned_record(root, name, .DESCRIPTOR, binding, limits, allocator);
	if failure != .NONE {
		return failure;
	}


	defer store_free_windows_head(*descriptor, allocator);

	reference := ([]Store_Wire_Value).{5, manifest.data + 2};
	length := descriptor.bytes.count.(u64);
	key := descriptor.record.blob_key;
	if !store_reference_matches(reference, .DESCRIPTOR, length, key) {
		return .UNSAFE_FILE;
	}


	blob_failure, blob := store_read_blob_record(root, key, .DESCRIPTOR, length, limits, binding, allocator, descriptor.bytes);
	if blob_failure == .NONE {
		free_store_wire_decoded(*blob);
	}

	return blob_failure;
}

store_reconcile_head :: (
	root: *Store_Windows_Root,
	proposal: []u8,
	predecessor: []u8,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> Store_Head_Observation {
	if !proposal.count {
		return .UNREADABLE;
	}


	failure, head := store_read_owned_head(root, binding, limits, allocator);
	if failure != .NONE {
		if failure == .NOT_FOUND && !predecessor.count {
			return .PREDECESSOR;
		}


		return .UNREADABLE;
	}


	defer store_free_windows_head(*head, allocator);

	if bytes_equal(head.bytes, proposal) {
		return .PROPOSAL;
	}


	if bytes_equal(head.bytes, predecessor) {
		return .PREDECESSOR;
	}


	return .DIFFERENT_HEAD;
}

store_reconcile_pending :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	limits: Store_Wire_Limits,
	allocator: Allocator = context.allocator
) -> Store_Head_Observation {
	pending := *root.pending;
	if !pending.proposal.count {
		return .UNREADABLE;
	}


	observed := store_reconcile_head(root, pending.proposal, pending.predecessor, binding, limits, allocator);
	if observed != .PROPOSAL && observed != .PREDECESSOR {
		return observed;
	}


	if observed == .PREDECESSOR {
		failure, staging, _ := store_open_directory(root.directory, root.identity, .STAGING, false);
		if failure == .NONE {
			if store_private_acl(staging, false) {
				store_discard_staging(staging, pending.epoch, pending.sequence, pending.ordinal, pending.staged);
			}
			CloseHandle(staging);
		}
	}

	free(pending.proposal.data,, pending.allocator);
	free(pending.predecessor.data,, pending.allocator);
	pending.* = {};
	return observed;
}

store_publish_head :: (
	staging: HANDLE,
	root: HANDLE,
	owner_epoch: u64,
	sequence: u64,
	ordinal: u64,
	staged_identity: Store_File_Identity,
	expected_head: *Store_File_Identity
) -> Store_Head_Failure {
	if !owner_epoch || !ordinal {
		return .INVALID;
	}


	staging_failure, staging_identity := store_check_open_root(staging);
	root_failure, root_identity := store_check_open_root(root);
	if (
		staging_failure != .NONE || root_failure != .NONE
		|| staging_identity.volume_serial != root_identity.volume_serial
		|| staged_identity.volume_serial != root_identity.volume_serial
	) {
		return .UNSAFE_DIRECTORY;
	}


	filename := store_staging_filename(owner_epoch, sequence, ordinal);
	status, file := store_open_relative_file(staging, filename, STORE_STAGING_ACCESS, STORE_FILE_OPEN);
	if status < 0 {
		return .IO_ERROR;
	}


	defer CloseHandle(file);

	file_failure, file_size := store_open_file_size(file);
	identity_ok, identity := store_open_file_identity(file);
	if file_failure != .NONE || file_size <= 0 || !identity_ok || !store_same_file(identity, staged_identity) {
		return .STALE;
	}


	head_name := u16.[#char "h", #char "e", #char "a", #char "d", #char ".", #char "t", #char "x", #char "t"];
	rename: Store_Native_Blob_Rename;
	rename.root = root;
	rename.name_bytes = size_of(type_of(head_name));
	memcpy(rename.name.data, head_name.data, rename.name_bytes);
	information_class: u32 = STORE_FILE_RENAME_INFORMATION;
	previous: HANDLE;
	defer {
		if previous {
			CloseHandle(previous);
		}
	}

	if expected_head {
		probe_status, probe := store_open_relative_file(
			root,
			head_name,
			FILE_GENERIC_READ | STORE_SYNCHRONIZE,
			STORE_FILE_OPEN,
			FILE_SHARE_READ | FILE_SHARE_DELETE
		);
		if probe_status < 0 {
			return .STALE;
		}


		previous = probe;
		previous_failure, previous_size := store_open_file_size(previous);
		previous_ok, previous_identity := store_open_file_identity(previous);
		if previous_failure != .NONE || previous_size <= 0 || !previous_ok || !store_same_file(previous_identity, expected_head.*) {
			return .STALE;
		}


		rename.flags = STORE_RENAME_REPLACE_IF_EXISTS | STORE_RENAME_POSIX_SEMANTICS;
		information_class = STORE_FILE_RENAME_INFORMATION_EX;
	}


	io_status: Store_Native_IO_Status;
	#if TEST_HOOKS {
		if test_store_rename_attempt {
			test_store_rename_attempt(staging, filename, root, head_name, !!expected_head);
		}
	}

	rename_status: s32;
	#if TEST_HOOKS {
		if expected_head && test_store_reject_head_replace && test_store_reject_head_replace() {
			rename_status = -1;
		} else {
			rename_status = NtSetInformationFile(file, *io_status, *rename, size_of(Store_Native_Blob_Rename), information_class);
		}
	} else {
		rename_status = NtSetInformationFile(file, *io_status, *rename, size_of(Store_Native_Blob_Rename), information_class);
	}

	if rename_status < 0 {
		if !expected_head && rename_status.(u32, no_check) == STORE_STATUS_OBJECT_NAME_COLLISION {
			return .STALE;
		}


		return .UNCERTAIN;
	}


	return .NONE;
}

store_write_staging :: (
	directory: HANDLE,
	owner_epoch: u64,
	sequence: u64,
	ordinal: u64,
	bytes: []u8,
	file_limit: u64
) -> (failure: Store_Staging_Failure, identity: Store_File_Identity) {
	if !owner_epoch || !ordinal || bytes.count <= 0 || !bytes.data || bytes.count.(u64) > file_limit {
		return .INVALID, {};
	}


	directory_failure, directory_identity := store_check_open_root(directory);
	if directory_failure != .NONE {
		return .UNSAFE_DIRECTORY, {};
	}


	filename := store_staging_filename(owner_epoch, sequence, ordinal);
	status, file := store_open_relative_file(directory, filename, STORE_STAGING_ACCESS, STORE_FILE_CREATE);
	if status < 0 {
		if status.(u32, no_check) == STORE_STATUS_OBJECT_NAME_COLLISION {
			return .COLLISION, {};
		}


		return .IO_ERROR, {};
	}


	complete := false;
	defer {
		if !complete {
			delete_file: BOOL = 1;
			#if TEST_HOOKS {
				if test_store_staging_attempt {
					test_store_staging_attempt(.DISCARD, directory, filename, 0);
				}
			}

			SetFileInformationByHandle(file, .FileDispositionInfo, *delete_file, size_of(BOOL));
			CloseHandle(file);
		}
	}

	ok, identity := store_open_file_identity(file);
	if !ok || identity.volume_serial != directory_identity.volume_serial {
		return .IO_ERROR, {};
	}


	offset: s64;
	while offset < bytes.count {
		requested := min(bytes.count - offset, 1 << 20).(u32);
		written: DWORD;
		#if TEST_HOOKS {
			if test_store_staging_attempt {
				test_store_staging_attempt(.WRITE, directory, filename, requested);
			}
			if test_store_reject_staging && test_store_reject_staging(.WRITE) {
				return .IO_ERROR, {};
			}
		}


		if !WriteFile(file, bytes.data + offset, requested, *written, null) || written != requested {
			return .IO_ERROR, {};
		}


		offset += written;
	}


	#if TEST_HOOKS {
		if test_store_staging_attempt {
			test_store_staging_attempt(.FLUSH, directory, filename, 0);
		}
		if test_store_reject_staging && test_store_reject_staging(.FLUSH) {
			return .IO_ERROR, {};
		}
	}


	if !FlushFileBuffers(file) {
		return .IO_ERROR, {};
	}


	if !CloseHandle(file) {
		return .IO_ERROR, {};
	}


	complete = true;
	return .NONE, identity;
}

store_install_blob :: (
	staging: HANDLE,
	blob_directory: HANDLE,
	owner_epoch: u64,
	sequence: u64,
	ordinal: u64,
	staged_identity: Store_File_Identity,
	key: Digest_128
) -> Store_Staging_Failure {
	name := store_blob_filename(key);
	return store_install_immutable(staging, blob_directory, owner_epoch, sequence, ordinal, staged_identity, name);
}

store_install_immutable :: (
	staging: HANDLE,
	blob_directory: HANDLE,
	owner_epoch: u64,
	sequence: u64,
	ordinal: u64,
	staged_identity: Store_File_Identity,
	name: []u16
) -> Store_Staging_Failure {
	if !owner_epoch || !ordinal {
		return .INVALID;
	}


	staging_failure, staging_identity := store_check_open_root(staging);
	blob_failure, directory_identity := store_check_open_root(blob_directory);
	if (
		staging_failure != .NONE || blob_failure != .NONE
		|| staging_identity.volume_serial != directory_identity.volume_serial
		|| staged_identity.volume_serial != directory_identity.volume_serial
	) {
		return .UNSAFE_DIRECTORY;
	}


	filename := store_staging_filename(owner_epoch, sequence, ordinal);
	status, file := store_open_relative_file(staging, filename, STORE_STAGING_ACCESS, STORE_FILE_OPEN);
	if status < 0 {
		return .IO_ERROR;
	}


	defer CloseHandle(file);

	file_failure, file_size := store_open_file_size(file);
	identity_ok, identity := store_open_file_identity(file);
	if file_failure != .NONE || file_size <= 0 || !identity_ok || !store_same_file(identity, staged_identity) {
		return .IO_ERROR;
	}


	rename: Store_Native_Blob_Rename;
	rename.root = blob_directory;
	rename.name_bytes = (name.count * size_of(u16)).(u32);
	memcpy(rename.name.data, name.data, rename.name_bytes);
	io_status: Store_Native_IO_Status;
	#if TEST_HOOKS {
		if test_store_rename_attempt {
			test_store_rename_attempt(staging, filename, blob_directory, name, false);
		}
		if test_store_reject_blob_install && test_store_reject_blob_install() {
			return .IO_ERROR;
		}
	}


	rename_status := NtSetInformationFile(file, *io_status, *rename, size_of(Store_Native_Blob_Rename), STORE_FILE_RENAME_INFORMATION);
	if rename_status < 0 {
		if rename_status.(u32, no_check) == STORE_STATUS_OBJECT_NAME_COLLISION {
			return store_compare_existing_blob(file, file_size, blob_directory, name, directory_identity.volume_serial);
		}


		return .IO_ERROR;
	}


	return .NONE;
}

store_prepare_windows_writer :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	limits: Store_Limits,
	configuration: Store_Policy_Registration,
	allocator: Allocator = context.allocator
) -> (outcome: Store_Layout_Outcome, epoch: u64) {
	layout, epoch := store_select_windows_writer(root, binding, limits, configuration, allocator);
	if layout == .INITIALISATION_REQUIRED && epoch {
		layout = store_prepare_windows_layout(root, binding, epoch, limits, true, allocator);
	}

	return layout, (ifx layout == .READY then epoch else 0);
}

store_select_windows_writer :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	limits: Store_Limits,
	configuration: Store_Policy_Registration,
	allocator: Allocator
) -> (outcome: Store_Layout_Outcome, epoch: u64) {
	if !configuration.reserve_writer_epoch {
		return .CONFIGURATION_REQUIRED, 0;
	}

	layout := store_prepare_windows_layout(root, binding, 0, limits, false, allocator);
	floor: u64;
	if layout == .READY {
		failure, manifest := store_read_committed_manifest(root, binding, limits.wire, allocator);
		if failure != .NONE {
			return .UNAVAILABLE, 0;
		}


		floor = manifest.values[9].number;
		free_store_wire_decoded(*manifest);
	} else if layout != .INITIALISATION_REQUIRED || !configuration.authorise_initialisation {
		return layout, 0;
	}


	epoch := configuration.reserve_writer_epoch(floor, configuration.epoch_data);
	if epoch <= floor {
		return .CONFIGURATION_REQUIRED, 0;
	}


	return layout, epoch;
}

store_prepare_windows_layout :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	writer_epoch: u64,
	limits: Store_Limits,
	authorised_initialisation: bool,
	allocator: Allocator = context.allocator
) -> Store_Layout_Outcome {
	if root.pending.proposal.count {
		return .UNCERTAIN;
	}


	if !root.lock {
		return .UNAVAILABLE;
	}


	if store_root_accepts_bootstrap(root) {
		if !authorised_initialisation {
			return .INITIALISATION_REQUIRED;
		}


		bootstrap := store_bootstrap_windows(root, binding, writer_epoch, limits, true, allocator);
		if bootstrap == .UNCERTAIN {
			return .UNCERTAIN;
		}


		if bootstrap != .COMMITTED {
			return .UNAVAILABLE;
		}
	}

	for Store_Directory_Kind.[.STAGING, .BLOBS] {
		failure, directory, _ := store_open_directory(root.directory, root.identity, it, false);
		if failure != .NONE {
			return .UNAVAILABLE;
		}


		private := store_private_acl(directory, false);
		CloseHandle(directory);
		if !private {
			return .UNAVAILABLE;
		}
	}


	failure, manifest := store_read_committed_manifest(root, binding, limits.wire, allocator);
	if failure != .NONE {
		return .UNAVAILABLE;
	}


	free_store_wire_decoded(*manifest);
	return .READY;
}

store_bootstrap_windows :: (
	root: *Store_Windows_Root,
	binding: *Store_Record_Binding,
	writer_epoch: u64,
	limits: Store_Limits,
	authorised: bool,
	allocator: Allocator = context.allocator,
	allow_quarantine := false
) -> Store_Bootstrap_Outcome {
	if !authorised {
		return .NOT_AUTHORISED;
	}


	ok, records := store_encode_bootstrap(binding, writer_epoch, limits, allocator);
	if !ok {
		return .NOT_PREPARED;
	}


	defer store_free_bootstrap(*records, allocator);

	if !store_root_accepts_bootstrap(root, allow_quarantine) {
		return .NOT_EMPTY;
	}


	staging_failure, staging, _ := store_open_directory(root.directory, root.identity, .STAGING, true);
	if staging_failure != .NONE {
		return .INCOMPLETE;
	}


	defer CloseHandle(staging);

	if !store_private_acl(staging, false) {
		return .INCOMPLETE;
	}


	blob_failure, blobs, blobs_identity := store_open_directory(root.directory, root.identity, .BLOBS, true);
	if blob_failure != .NONE {
		return .INCOMPLETE;
	}


	defer CloseHandle(blobs);

	if !store_private_acl(blobs, false) {
		return .INCOMPLETE;
	}


	descriptor := store_stage_manifest_blob(staging, blobs, blobs_identity, writer_epoch, 0, 1, records.descriptor, records.descriptor_key);
	if !descriptor {
		return .INCOMPLETE;
	}


	descriptor_failure, descriptor_identity := store_write_staging(staging, writer_epoch, 0, 2, xx records.descriptor, records.descriptor.count.(u64));
	if descriptor_failure != .NONE {
		return .INCOMPLETE;
	}
	#if TEST_HOOKS {
		if test_store_publication_checkpoint {
			test_store_publication_checkpoint(.STAGED, 0, 2);
		}
	}


	name := u16.[#char "d", #char "e", #char "s", #char "c", #char "r", #char "i", #char "p", #char "t", #char "o", #char "r", #char ".", #char "t", #char "x", #char "t"];
	if store_install_immutable(staging, root.directory, writer_epoch, 0, 2, descriptor_identity, name) != .NONE {
		return .INCOMPLETE;
	}
	#if TEST_HOOKS {
		if test_store_publication_checkpoint {
			test_store_publication_checkpoint(.INSTALLED, 0, 2);
		}
	}


	if !store_stage_manifest_blob(staging, blobs, blobs_identity, writer_epoch, 0, 3, records.manifest, records.manifest_key) {
		return .INCOMPLETE;
	}


	head_failure, head_identity := store_write_staging(staging, writer_epoch, 0, 4, xx records.head, records.head.count.(u64));
	if head_failure != .NONE {
		return .INCOMPLETE;
	}
	#if TEST_HOOKS {
		if test_store_publication_checkpoint {
			test_store_publication_checkpoint(.STAGED, 0, 4);
		}
	}


	publication := store_publish_head(staging, root.directory, writer_epoch, 0, 4, head_identity, null);
	if publication == .NONE {
		#if TEST_HOOKS {
			if test_store_publication_checkpoint {
				test_store_publication_checkpoint(.HEAD_REPLACED, 0, 4);
			}
		}
		return .COMMITTED;
	}


	if publication != .UNCERTAIN {
		return .INCOMPLETE;
	}


	observed := store_reconcile_head(root, xx records.head, {}, binding, limits.wire, allocator);
	if observed == .PROPOSAL {
		return .COMMITTED;
	}


	if observed == .PREDECESSOR {
		store_discard_staging(staging, writer_epoch, 0, 4, head_identity);
		return .INCOMPLETE;
	}


	root.pending = {xx records.head, {}, allocator, writer_epoch, 0, 4, head_identity};
	records.head = {};
	return .UNCERTAIN;
}

store_stage_manifest_blob :: (
	staging: HANDLE,
	blobs: HANDLE,
	blobs_identity: Store_File_Identity,
	writer_epoch: u64,
	sequence: u64,
	ordinal: u64,
	text: string,
	key: Digest_128
) -> bool {
	failure, shard, _ := store_open_directory(blobs, blobs_identity, .SHARD, true, key.bytes[0]);
	if failure != .NONE {
		return false;
	}


	defer CloseHandle(shard);

	if !store_private_acl(shard, false) {
		return false;
	}


	stage_failure, staged := store_write_staging(staging, writer_epoch, sequence, ordinal, xx text, text.count.(u64));
	if stage_failure != .NONE {
		return false;
	}


	#if TEST_HOOKS {
		if test_store_publication_checkpoint {
			test_store_publication_checkpoint(.STAGED, sequence, ordinal);
		}
	}


	installation := store_install_blob(staging, shard, writer_epoch, sequence, ordinal, staged, key);
	if installation != .NONE {
		store_discard_staging(staging, writer_epoch, sequence, ordinal, staged);
	}
	#if TEST_HOOKS {
		if installation == .NONE || installation == .ALREADY_PRESENT {
			if test_store_publication_checkpoint {
				test_store_publication_checkpoint(.INSTALLED, sequence, ordinal);
			}
		}
	}

	return installation == .NONE || installation == .ALREADY_PRESENT;
}

store_blob_filename :: (key: Digest_128) -> [36]u16 {
	DIGITS :: "0123456789ABCDEF";

	filename: [36]u16;
	for key.bytes {
		filename[it_index * 2] = DIGITS[it >> 4];
		filename[it_index * 2 + 1] = DIGITS[it & 0xF];
	}

	filename[32] = #char ".";
	filename[33] = #char "t";
	filename[34] = #char "x";
	filename[35] = #char "t";
	return filename;
}

store_read_blob_record :: (
	root: *Store_Windows_Root,
	key: Digest_128,
	kind: Store_Wire_Kind,
	wire_bytes: u64,
	limits: Store_Wire_Limits,
	binding: *Store_Record_Binding = null,
	allocator: Allocator = context.allocator,
	expected_bytes: []u8 = {}
) -> (failure: Store_Read_Failure, record: Store_Wire_Decoded) {
	if !root.lock || kind == .HEAD || !store_record_schema(kind) {
		return .UNSAFE_FILE, {};
	}


	bound := limits.file_bytes;
	if kind == .MANIFEST || kind == .DESCRIPTOR {
		bound = min(bound, limits.manifest_bytes);
	}

	if !wire_bytes || wire_bytes > bound {
		return .INVALID_SIZE, {};
	}


	blob_failure, blobs, blobs_identity := store_open_directory(root.directory, root.identity, .BLOBS, false);
	if blob_failure != .NONE {
		return .IO_ERROR, {};
	}


	defer CloseHandle(blobs);

	if !store_private_acl(blobs, false) {
		return .UNSAFE_FILE, {};
	}


	shard_failure, shard, shard_identity := store_open_directory(blobs, blobs_identity, .SHARD, false, key.bytes[0]);
	if shard_failure != .NONE {
		return .IO_ERROR, {};
	}


	defer CloseHandle(shard);

	if !store_private_acl(shard, false) {//LATER: whenever we are passing a primative literal, name that arg.
		return .UNSAFE_FILE, {};
	}


	filename := store_blob_filename(key);
	status, file := store_open_relative_file(shard, filename, FILE_GENERIC_READ | STORE_SYNCHRONIZE, STORE_FILE_OPEN, FILE_SHARE_READ);
	if status < 0 {
		return .IO_ERROR, {};
	}


	defer CloseHandle(file);

	identity_ok, identity := store_open_file_identity(file);
	if !identity_ok || identity.volume_serial != shard_identity.volume_serial || !store_private_acl(file, false) {
		return .UNSAFE_FILE, {};
	}


	read_failure, bytes := store_read_open_file(file, min(wire_bytes, limits.transaction_bytes), allocator);
	if read_failure != .NONE {
		return read_failure, {};
	}


	defer free(bytes.data,, allocator);

	if bytes.count.(u64) != wire_bytes {
		return .INVALID_SIZE, {};
	}


	if expected_bytes.count && !bytes_equal(bytes, expected_bytes) {
		return .UNSAFE_FILE, {};
	}


	ok, decoded := decode_store_record(bytes.(string), kind, limits, allocator, binding);
	if !ok {
		return .UNSAFE_FILE, {};
	}


	if decoded.blob_key != key {
		free_store_wire_decoded(*decoded);
		return .UNSAFE_FILE, {};
	}


	return .NONE, decoded;
}

store_compare_existing_blob :: (
	staged: HANDLE,
	staged_size: s64,
	directory: HANDLE,
	filename: []u16,
	volume_serial: u64
) -> Store_Staging_Failure {
	status, existing := store_open_relative_file(directory, filename, FILE_GENERIC_READ | STORE_SYNCHRONIZE, STORE_FILE_OPEN);
	if status < 0 {
		return .IO_ERROR;
	}


	defer CloseHandle(existing);

	existing_failure, existing_size := store_open_file_size(existing);
	identity_ok, identity := store_open_file_identity(existing);
	if existing_failure != .NONE || !identity_ok || identity.volume_serial != volume_serial {
		return .IO_ERROR;
	}


	if existing_size != staged_size {
		return .COLLISION;
	}


	staged_bytes: [4096]u8;
	existing_bytes: [4096]u8;
	remaining := staged_size;
	while remaining > 0 {
		requested := min(remaining, staged_bytes.count).(u32);
		staged_read: DWORD;
		existing_read: DWORD;
		if (
			!store_read_file(staged, staged_bytes.data, requested, *staged_read) || staged_read != requested
			|| !store_read_file(existing, existing_bytes.data, requested, *existing_read) || existing_read != requested
		) {
			return .IO_ERROR;
		}


		if memcmp(staged_bytes.data, existing_bytes.data, requested) {
			return .COLLISION;
		}


		remaining -= requested;
	}


	return .ALREADY_PRESENT;
}

store_staging_filename :: (owner_epoch: u64, sequence: u64, ordinal: u64) -> [54]u16 {
	filename: [54]u16;
	store_write_staging_hex(filename.data, owner_epoch);
	filename[16] = #char "-";
	store_write_staging_hex(filename.data + 17, sequence);
	filename[33] = #char "-";
	store_write_staging_hex(filename.data + 34, ordinal);
	filename[50] = #char ".";
	filename[51] = #char "t";
	filename[52] = #char "m";
	filename[53] = #char "p";
	return filename;
}

store_open_directory :: (
	parent: HANDLE,
	expected_parent: Store_File_Identity,
	kind: Store_Directory_Kind,
	create: bool,
	shard: u8 = 0
) -> (failure: Store_Lock_Failure, directory: HANDLE, identity: Store_File_Identity) {
	DIGITS :: "0123456789ABCDEF";

	staging := u16.[#char "s", #char "t", #char "a", #char "g", #char "i", #char "n", #char "g"];
	blobs := u16.[#char "b", #char "l", #char "o", #char "b", #char "s"];
	shard_name := u16.[DIGITS[shard >> 4], DIGITS[shard & 0xF]];
	filename: []u16;
	if kind == {
		case .STAGING;	filename = staging;
		case .BLOBS;	filename = blobs;
		case .SHARD;	filename = shard_name;
		case;
			return .UNSAFE_FILE, INVALID_HANDLE_VALUE, {};
	}


	disposition := (ifx create then STORE_FILE_OPEN_IF else STORE_FILE_OPEN).(u32);
	failure, directory, identity := store_open_named_directory(parent, expected_parent, filename, disposition);
	return failure, directory, identity;
}

store_open_named_directory :: (
	parent: HANDLE,
	expected_parent: Store_File_Identity,
	filename: []u16,
	disposition: u32,
	extra_access: u32 = 0
) -> (failure: Store_Lock_Failure, directory: HANDLE, identity: Store_File_Identity) {
	parent_failure, parent_identity := store_check_open_root(parent);
	if parent_failure != .NONE {
		return parent_failure, INVALID_HANDLE_VALUE, {};
	}


	if !store_same_file(parent_identity, expected_parent) {
		return .UNSAFE_FILE, INVALID_HANDLE_VALUE, {};
	}


	status, directory := store_open_relative_file(
		parent,
		filename,
		FILE_GENERIC_READ | FILE_GENERIC_WRITE | FILE_GENERIC_EXECUTE | STORE_SYNCHRONIZE | extra_access,
		disposition,
		FILE_SHARE_READ | FILE_SHARE_WRITE,
		STORE_FILE_DIRECTORY_FILE
	);
	if status < 0 {
		return .IO_ERROR, INVALID_HANDLE_VALUE, {};
	}


	failure, identity := store_check_open_root(directory);
	if failure != .NONE || identity.volume_serial != parent_identity.volume_serial {
		CloseHandle(directory);
		return (ifx failure != .NONE then failure else .UNSAFE_FILE), INVALID_HANDLE_VALUE, {};
	}


	return .NONE, directory, identity;
}

store_quarantine_windows_layout :: (root: *Store_Windows_Root, epoch: u64, head_identity: Store_File_Identity) -> (complete: bool, moved: bool) {
	quarantine_name := u16.[#char "q", #char "u", #char "a", #char "r", #char "a", #char "n", #char "t", #char "i", #char "n", #char "e"];
	failure, quarantine, identity := store_open_named_directory(root.directory, root.identity, quarantine_name, STORE_FILE_OPEN_IF);
	if failure != .NONE {
		return false, false;
	}


	defer CloseHandle(quarantine);

	if !store_private_acl(quarantine, false) {
		return false, false;
	}


	epoch_name: [16]u16;
	store_write_staging_hex(epoch_name.data, epoch);
	destination_failure, destination, _ := store_open_named_directory(quarantine, identity, epoch_name, STORE_FILE_CREATE);
	if destination_failure != .NONE {
		return false, false;
	}


	defer CloseHandle(destination);

	if !store_private_acl(destination, false) {
		return false, true;
	}


	head := u16.[#char "h", #char "e", #char "a", #char "d", #char ".", #char "t", #char "x", #char "t"];
	descriptor := u16.[#char "d", #char "e", #char "s", #char "c", #char "r", #char "i", #char "p", #char "t", #char "o", #char "r", #char ".", #char "t", #char "x", #char "t"];
	blobs := u16.[#char "b", #char "l", #char "o", #char "b", #char "s"];
	staging := u16.[#char "s", #char "t", #char "a", #char "g", #char "i", #char "n", #char "g"];
	entries: [4][]u16 = [head, descriptor, blobs, staging];
	for name: entries {
		directory := it_index >= 2;
		kind := (ifx directory then STORE_FILE_DIRECTORY_FILE else STORE_FILE_NON_DIRECTORY_FILE).(u32);
		status, file := store_open_relative_file(root.directory, name, FILE_GENERIC_READ | STORE_SYNCHRONIZE | STORE_DELETE, STORE_FILE_OPEN, 0, kind);
		if status.(u32, no_check) == STORE_STATUS_OBJECT_NAME_NOT_FOUND {
			if it_index == 0 && head_identity.volume_serial {
				return false, true;
			}


			continue;
		}


		if status < 0 {
			return false, true;
		}


		defer CloseHandle(file);

		ok, identity := store_open_file_identity(file);
		if !ok || identity.volume_serial != root.identity.volume_serial || !store_private_acl(file, false) {
			return false, true;
		}


		if it_index == 0 && !store_same_file(identity, head_identity) {
			return false, true;
		}


		if directory {
			if store_check_open_root(file) != .NONE {
				return false, true;
			}
		} else if store_open_file_size(file) != .NONE {
			return false, true;
		}


		rename: Store_Native_Blob_Rename;
		rename.root = destination;
		rename.name_bytes = xx (name.count * size_of(u16));
		memcpy(rename.name.data, name.data, rename.name_bytes);
		io_status: Store_Native_IO_Status;
		#if TEST_HOOKS {
			if test_store_rename_attempt {
				test_store_rename_attempt(root.directory, name, destination, name, false);
			}
		}

		if NtSetInformationFile(file, *io_status, *rename, size_of(Store_Native_Blob_Rename), STORE_FILE_RENAME_INFORMATION) < 0 {
			return false, true;
		}


		#if TEST_HOOKS {
			if test_store_publication_checkpoint {
				test_store_publication_checkpoint(.QUARANTINED, epoch, it_index.(u64) + 1);
			}
		}
	}


	return true, true;
}

store_open_relative_file :: (
	directory: HANDLE,
	filename: []u16,
	access: u32,
	disposition: u32,
	sharing: u32 = 0,
	object_kind: u32 = STORE_FILE_NON_DIRECTORY_FILE,
	security_descriptor: *void = null
) -> (status: s32, file: HANDLE) {
	name_bytes := (filename.count * size_of(u16)).(u16);
	name := Store_Native_Name.{length = name_bytes, maximum_length = name_bytes, buffer = filename.data};
	attributes := Store_Native_Object_Attributes.{
		length = size_of(Store_Native_Object_Attributes),
		root = directory,
		name = *name,
		flags = STORE_OBJ_CASE_INSENSITIVE | STORE_OBJ_DONT_REPARSE,
		security_descriptor = security_descriptor
	};

	file: HANDLE;
	io_status: Store_Native_IO_Status;
	#if TEST_HOOKS {
		if test_store_open_attempt {
			test_store_open_attempt(directory, filename, access, disposition, object_kind == STORE_FILE_DIRECTORY_FILE);
		}
	}
	status := NtCreateFile(
		*file,
		access,
		*attributes,
		*io_status,
		null,
		FILE_ATTRIBUTE_NORMAL,
		sharing,
		disposition,
		STORE_FILE_SYNCHRONOUS_IO_NONALERT | object_kind | STORE_FILE_OPEN_REPARSE_POINT,
		null,
		0
	);

	return status, file;
}

store_write_staging_hex :: (destination: *u16, value: u64) {
	DIGITS :: "0123456789ABCDEF";
	for 0..15 {
		destination[it] = DIGITS[(value >> ((15 - it) * 4)) & 0xF];
	}
}

store_open_file_identity :: (handle: HANDLE) -> (ok: bool, identity: Store_File_Identity) {
	identity: Store_File_Identity;
	if !store_get_file_information(handle, .FileIdInfo, *identity, size_of(Store_File_Identity)) {
		return false, {};
	}


	return true, identity;
}

store_same_file :: (left: Store_File_Identity, right: Store_File_Identity) -> bool {
	return left.volume_serial == right.volume_serial && !memcmp(left.file_id.data, right.file_id.data, left.file_id.count);
}

#if TEST_HOOKS {
	#scope_module
	test_store_file_information_attempt: (handle: HANDLE, class: FILE_INFO_BY_HANDLE_CLASS, capacity: u32);
	test_store_file_read_attempt: (handle: HANDLE, requested: u32);
	test_store_file_rewind_attempt: (handle: HANDLE);
	#scope_file
}

store_get_file_information :: inline (handle: HANDLE, class: FILE_INFO_BY_HANDLE_CLASS, buffer: *void, capacity: u32) -> BOOL {
	#if TEST_HOOKS {
		if test_store_file_information_attempt {
			test_store_file_information_attempt(handle, class, capacity);
		}
	}
	return GetFileInformationByHandleEx(handle, class, buffer, capacity);
}

store_read_file :: inline (handle: HANDLE, buffer: *void, requested: u32, copied: *DWORD) -> BOOL {
	#if TEST_HOOKS {
		if test_store_file_read_attempt {
			test_store_file_read_attempt(handle, requested);
		}
	}
	return ReadFile(handle, buffer, requested, copied);
}

store_open_file_size :: (handle: HANDLE) -> (failure: Store_Read_Failure, size: s64) {
	standard: FILE_STANDARD_INFO;
	tag: Store_File_Attribute_Tag;
	if (
		!store_get_file_information(handle, .FileStandardInfo, *standard, size_of(FILE_STANDARD_INFO))
		|| !store_get_file_information(handle, .FileAttributeTagInfo, *tag, size_of(Store_File_Attribute_Tag))
	) {
		return .IO_ERROR, 0;
	}


	if standard.Directory || standard.DeletePending || standard.NumberOfLinks != 1 || (tag.attributes & FILE_ATTRIBUTE_REPARSE_POINT) {
		return .UNSAFE_FILE, 0;
	}


	return .NONE, standard.EndOfFile.QuadPart;
}

store_read_open_file :: (handle: HANDLE, file_limit: u64, allocator: Allocator) -> (failure: Store_Read_Failure, bytes: []u8) {
	failure, size := store_open_file_size(handle);
	if failure != .NONE {
		return failure, [];
	}


	if size <= 0 || size.(u64) > file_limit {
		return .INVALID_SIZE, [];
	}


	beginning: LARGE_INTEGER;
	#if TEST_HOOKS {
		if test_store_file_rewind_attempt {
			test_store_file_rewind_attempt(handle);
		}
	}
	if !SetFilePointerEx(handle, beginning, null, .FILE_BEGIN) {
		return .IO_ERROR, [];
	}


	ok, bytes := try_output_array(allocator, size, u8);
	if !ok {
		return .OUT_OF_MEMORY, [];
	}


	offset: s64;
	while offset < bytes.count {
		requested := min(bytes.count - offset, 1 << 20).(u32);
		copied: DWORD;
		if !store_read_file(handle, bytes.data + offset, requested, *copied) || copied != requested {
			free(bytes.data,, allocator);
			return .IO_ERROR, [];
		}


		offset += copied;
	}


	final_failure, final_size := store_open_file_size(handle);
	if final_failure != .NONE || final_size != bytes.count {
		free(bytes.data,, allocator);
		if final_failure != .NONE {
			return final_failure, [];
		}


		return .IO_ERROR, [];
	}


	return .NONE, bytes;
}

#scope_file

STORE_OBJ_CASE_INSENSITIVE	:: 0x40;
STORE_OBJ_DONT_REPARSE		:: 0x1000;
STORE_SYNCHRONIZE			:: 0x00100000;
STORE_DELETE				:: 0x00010000;
STORE_STAGING_ACCESS		:: FILE_GENERIC_READ | FILE_GENERIC_WRITE | STORE_SYNCHRONIZE | STORE_DELETE;

STORE_FILE_OPEN						:: 1;
STORE_FILE_CREATE					:: 2;
STORE_FILE_OPEN_IF					:: 3;
STORE_FILE_FS_DEVICE_INFORMATION	:: 4;
STORE_FILE_DEVICE_DISK				:: 7;
STORE_FILE_RENAME_INFORMATION		:: 10;
STORE_FILE_RENAME_INFORMATION_EX	:: 65;
STORE_RENAME_REPLACE_IF_EXISTS		:: 0x1;
STORE_RENAME_POSIX_SEMANTICS		:: 0x2;
STORE_FILE_REMOTE_DEVICE			:: 0x10;
STORE_FILE_SYNCHRONOUS_IO_NONALERT	:: 0x20;
STORE_FILE_NON_DIRECTORY_FILE		:: 0x40;
STORE_FILE_DIRECTORY_FILE			:: 0x1;
STORE_FILE_OPEN_REPARSE_POINT		:: 0x00200000;
STORE_STATUS_SHARING_VIOLATION		:: 0xC0000043;
STORE_STATUS_OBJECT_NAME_COLLISION	:: 0xC0000035;
STORE_STATUS_OBJECT_NAME_NOT_FOUND	:: 0xC0000034;

// Matches the counted UTF-16 name expected by Windows-native path operations.
Store_Native_Name :: struct {
	length:			u16;
	maximum_length:	u16;
	buffer:			*u16;
}

// Supplies the native object attributes used for opening a name relative to an existing handle.
Store_Native_Object_Attributes :: struct {
	length:							u32;
	root:							HANDLE;
	name:							*Store_Native_Name;
	flags:							u32;
	security_descriptor:			*void;
	security_quality_of_service:	*void;
}

// Receives native I/O completion status and operation-specific result information.
Store_Native_IO_Status :: struct {
	status_or_pointer:	*void;
	information:		u64;
}

// Receives the native volume device information used when qualifying a store root.
Store_Native_Volume_Device :: struct {
	kind:				u32;
	characteristics:	u32;
}

// Supplies the native rename operation with its destination directory and name.
Store_Native_Blob_Rename :: struct {
	flags:		u32;
	root:		HANDLE;
	name_bytes:	u32;
	name:		[36]u16;
}

store_ntdll :: #library,system "Ntdll";
store_kernel32 :: #library,system "Kernel32";

NtCreateFile :: (
	file: *HANDLE,
	access: u32,
	attributes: *Store_Native_Object_Attributes,
	io_status: *Store_Native_IO_Status,
	allocation_size: *LARGE_INTEGER,
	file_attributes: u32,
	share_access: u32,
	disposition: u32,
	options: u32,
	extended_attributes: *void,
	extended_attributes_length: u32
) -> s32 #foreign store_ntdll;

NtQueryVolumeInformationFile :: (
	file: HANDLE,
	io_status: *Store_Native_IO_Status,
	information: *Store_Native_Volume_Device,
	length: u32,
	information_class: u32
) -> s32 #foreign store_ntdll;

NtSetInformationFile :: (
	file: HANDLE,
	io_status: *Store_Native_IO_Status,
	information: *Store_Native_Blob_Rename,
	length: u32,
	information_class: u32
) -> s32 #foreign store_ntdll;

GetVolumeInformationByHandleW :: (
	file: HANDLE,
	volume_name: *u16,
	volume_name_size: u32,
	volume_serial: *u32,
	maximum_component_length: *u32,
	filesystem_flags: *u32,
	filesystem_name: *u16,
	filesystem_name_size: u32
) -> BOOL #foreign store_kernel32;
