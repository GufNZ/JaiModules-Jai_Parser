/*
An epoch distinguishes service incarnations across process restarts.
Keeping the authority next to the project rather than in a session prevents a new process from accidentally inheriting the identity of an older one.

Issuers serialize reservation through a sibling lock and replace persisted state only after staging and flushing its successor.
This file owns that durability protocol; it does not manage source revisions or live handle generations.
*/

// R10 epoch issuer: a per-project `.jaiParserEpoch` file beside the store root, holding the authority namespace and the last reserved epoch.
// Reservation holds an exclusive sibling lock file, writes the successor to a staging file, flushes it and replaces the epoch file.
// Windows and POSIX (Linux, macOS) implementations exist (R11); only Windows has been run.
// Other platforms report the issuer as unavailable.

EPOCH_ISSUER_SUPPORTED :: OS == .WINDOWS || OS == .LINUX || OS == .MACOS;

EPOCH_FILE_NAME		:: ".jaiParserEpoch";
EPOCH_FILE_SCHEMA	:: "jai-cache-epoch/1";

EPOCH_FILE_MAXIMUM_BYTES :: 4096;

EPOCH_LOCK_ATTEMPTS :: 500;

EPOCH_LOCK_RETRY_MILLISECONDS :: 10;

// Identifies why an epoch operation could not advance its state.
Epoch_Failure :: enum u8 {
	NONE;					// The epoch operation succeeded.
	UNSUPPORTED_PLATFORM;	// The platform has no supported epoch file implementation.
	LOCK_UNAVAILABLE;		// The issuer could not acquire its native lock.
	IO_ERROR;				// Opening, reading or publishing issuer state failed.
	MALFORMED_FILE;			// The issuer state is not a valid epoch record.
	AUTHORITY_MISMATCH;		// The persisted record names a different issuer authority.
	EXHAUSTED;				// No larger epoch can be represented.
	RESOURCE_EXHAUSTED;		// Working storage was unavailable.
}

encode_epoch_file :: (authority_namespace: []u8, epoch: u64) -> string {
	return format_epoch_file(authority_namespace, epoch, null);
}

#scope_file

format_epoch_file :: (authority_namespace: []u8, epoch: u64, storage: *[]u8) -> string {
	digits: [20]u8;
	start := digits.count;
	value := epoch;
	while true {
		start -= 1;
		digits[start] = xx (#char "0" + value % 10);
		value /= 10;
		if !value {
			break;
		}
	}

	framing := EPOCH_FILE_SCHEMA.count + 3 + digits.count - start;
	if authority_namespace.count < 0 || authority_namespace.count > (S64_MAX - framing) / 2 {
		return "";
	}


	count := framing + 2 * authority_namespace.count;
	text: []u8;
	if storage {
		if count > storage.count {
			return "";
		}


		text = {data = storage.data, count = count};
	} else {
		ok:, text = try_output_array(context.allocator, count, u8);
		if !ok {
			return "";
		}
	}


	memcpy(text.data, EPOCH_FILE_SCHEMA.data, EPOCH_FILE_SCHEMA.count);
	cursor := EPOCH_FILE_SCHEMA.count;
	text[cursor] = "\n";
	cursor += 1;
	for authority_namespace {
		text[cursor] = UPPERCASE_HEX_DIGITS[it >> 4];
		text[cursor + 1] = UPPERCASE_HEX_DIGITS[it & 0x0F];
		cursor += 2;
	}

	text[cursor] = "\n";
	memcpy(text.data + cursor + 1, digits.data + start, digits.count - start);
	text[text.count - 1] = "\n";
	return text.(string);
}

#scope_export

// Strict: the exact schema line, the matching uppercase-hex namespace and a canonical decimal epoch, each LF-terminated, nothing else.
decode_epoch_file :: (text: string, authority_namespace: []u8) -> (failure: Epoch_Failure, epoch: u64) {
	if text.count < EPOCH_FILE_SCHEMA.count + 3 || slice(text, 0, EPOCH_FILE_SCHEMA.count) != EPOCH_FILE_SCHEMA
		|| text[EPOCH_FILE_SCHEMA.count] != "\n" || text[text.count - 1] != "\n" {
		return .MALFORMED_FILE, 0;
	}


	payload := slice(text, EPOCH_FILE_SCHEMA.count + 1, text.count - EPOCH_FILE_SCHEMA.count - 2);
	separator := find_index_from_left(payload, #char "\n");
	if separator < 0 {
		return .MALFORMED_FILE, 0;
	}


	digits := slice(payload, separator + 1, payload.count - separator - 1);
	if find_index_from_left(digits, #char "\n") >= 0 {
		return .MALFORMED_FILE, 0;
	}


	if separator % 2 || separator / 2 != authority_namespace.count {
		return .AUTHORITY_MISMATCH, 0;
	}


	for authority_namespace {
		if payload[2 * it_index] != UPPERCASE_HEX_DIGITS[it >> 4] || payload[2 * it_index + 1] != UPPERCASE_HEX_DIGITS[it & 0x0F] {
			return .AUTHORITY_MISMATCH, 0;
		}
	}


	if !digits.count || digits.count > 20 || (digits.count > 1 && digits[0] == "0") {
		return .MALFORMED_FILE, 0;
	}


	value: u64;
	for digits {
		if it < "0" || it > "9" {
			return .MALFORMED_FILE, 0;
		}


		digit: u64 = it - #char "0";
		if value > (U64_MAX - digit) / 10 {
			return .MALFORMED_FILE, 0;
		}


		value = value * 10 + digit;
	}


	return .NONE, value;
}

// Reserves a fresh epoch greater than both the last recorded one and `floor` (the highest writer epoch in any readable store head):
// Lock a sibling file rather than the epoch file itself: the protected path is replaced during commit, and every issuer must still contend on the same lock across that replacement.
reserve_epoch :: (directory: string, authority_namespace: []u8, floor: u64 = 0) -> (ok: bool, epoch: u64, failure: Epoch_Failure) {
	#if !EPOCH_ISSUER_SUPPORTED {
		return false, 0, .UNSUPPORTED_PLATFORM;
	} else {
		assert(authority_namespace.count > 0);
		if !directory.count || find_index_from_left(directory, 0) >= 0 {
			return false, 0, .IO_ERROR;
		}


		if authority_namespace.count > (EPOCH_FILE_MAXIMUM_BYTES - EPOCH_FILE_SCHEMA.count - 4) / 2 {
			return false, 0, .MALFORMED_FILE;
		}


		allocator := context.allocator;
		path_ok, epoch_path := try_host_join(allocator, directory, "/", EPOCH_FILE_NAME);
		if !path_ok {
			return false, 0, .RESOURCE_EXHAUSTED;
		}


		defer free(epoch_path.data,, allocator);

		lock_ok, lock_path := try_host_join(allocator, epoch_path, "", ".lock");
		if !lock_ok {
			return false, 0, .RESOURCE_EXHAUSTED;
		}


		defer free(lock_path.data,, allocator);

		staging_ok, staging_path := try_host_join(allocator, epoch_path, "", ".staging");
		if !staging_ok {
			return false, 0, .RESOURCE_EXHAUSTED;
		}


		defer free(staging_path.data,, allocator);

		native_epoch := prepare_epoch_path(epoch_path);
		if !native_epoch {
			return false, 0, .RESOURCE_EXHAUSTED;
		}


		defer free(native_epoch,, allocator);

		native_lock := prepare_epoch_path(lock_path);
		if !native_lock {
			return false, 0, .RESOURCE_EXHAUSTED;
		}


		defer free(native_lock,, allocator);

		native_staging := prepare_epoch_path(staging_path);
		if !native_staging {
			return false, 0, .RESOURCE_EXHAUSTED;
		}


		defer free(native_staging,, allocator);

		directory_path: Epoch_Path;
		#if OS != .WINDOWS {
			directory_path = prepare_epoch_path(directory);
			if !directory_path {
				return false, 0, .RESOURCE_EXHAUSTED;
			}


		}
		defer {
			if directory_path {
				free(directory_path,, allocator);
			}
		}

		lock_failure, lock := acquire_epoch_lock(native_lock);
		if lock_failure != .NONE {
			return false, 0, lock_failure;
		}


		defer release_epoch_lock(lock);

		last: u64;
		read_storage: [EPOCH_FILE_MAXIMUM_BYTES + 1]u8;
		read_failure, existing := read_small_file(native_epoch, read_storage);
		#if TEST_HOOKS {
			if epoch_test_hooks.fail_at == .READ {
				read_failure = .IO_ERROR;
			}
		}

		if read_failure != .NONE {
			return false, 0, read_failure;
		}


		if existing.count {
			failure, decoded := decode_epoch_file(existing, authority_namespace);
			if failure != .NONE {
				return false, 0, failure;
			}


			last = decoded;
		}


		base := max(last, floor);
		if base >= U64_MAX - 1 {
			return false, 0, .EXHAUSTED;
		}


		epoch := base + 1;
		storage := ([]u8).{data = read_storage.data, count = EPOCH_FILE_MAXIMUM_BYTES};
		text := format_epoch_file(authority_namespace, epoch, *storage);
		if !text.count {
			return false, 0, .MALFORMED_FILE;
		}


		#if TEST_HOOKS {
			if epoch_test_hooks.fail_at == .STAGING_WRITE {
				write_flushed_file(native_staging, slice(text, 0, text.count / 2));
				return false, 0, .IO_ERROR;
			}
		}


		if !write_flushed_file(native_staging, text) {
			return false, 0, .IO_ERROR;
		}


		#if TEST_HOOKS {
			if epoch_test_hooks.fail_at == .REPLACE {
				return false, 0, .IO_ERROR;
			}
		}


		if !replace_epoch_file(native_staging, native_epoch, directory_path) {
			return false, 0, .IO_ERROR;
		}


		return true, epoch, .NONE;
	}
}

#if TEST_HOOKS && EPOCH_ISSUER_SUPPORTED {
	// Selects the epoch transition where tests can inject a failure.
	Epoch_Fault_Point :: enum u8 {
		NONE;			// Do not inject a failure.
		READ;			// Fail while reading existing issuer state.
		STAGING_WRITE;	// Fail while writing the next issuer record.
		REPLACE;		// Fail before replacing the issuer file.
	}

	// `shared_lock` drops the exclusion the lock provides; `lock_attempts` shortens contention waits:
	// Carries test-only epoch fault controls without changing the normal transition interface.
	Epoch_Test_Hooks :: struct {
		fail_at:		Epoch_Fault_Point;
		shared_lock:	bool;
		lock_attempts	:= EPOCH_LOCK_ATTEMPTS;
	}

	epoch_test_hooks: Epoch_Test_Hooks;

	#if OS == .WINDOWS {
		Epoch_Lock :: HANDLE;
	} else {
		Epoch_Lock :: s32;
	}

	// Holds the lock file the way a `shared_lock` reservation would, standing in for a concurrent holder:
	hold_epoch_lock :: (directory: string) -> bool, Epoch_Lock {
		path := tprint("%/%.lock", directory, EPOCH_FILE_NAME);
		#if OS == .WINDOWS {
			lock := CreateFileW(utf8_to_wide(path,, temp), FILE_GENERIC_READ | FILE_GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
			return lock != INVALID_HANDLE_VALUE, lock;
		} else {
			fd := open(temp_c_string(path), O_RDWR | O_CREAT | O_CLOEXEC, EPOCH_FILE_MODE);
			if fd >= 0 && epoch_flock(fd, LOCK_EX | LOCK_NB) {
				close(fd);
				return false, -1;
			}


			return fd >= 0, fd;
		}
	}

	drop_epoch_lock :: (lock: Epoch_Lock) {
		release_epoch_lock(lock);
	}
}

#scope_module

#if OS == .WINDOWS {
	Native_Service_Path :: *u16;
} else {
	Native_Service_Path :: *u8;
}

prepare_native_service_path :: (path: string) -> Native_Service_Path {
	#if EPOCH_ISSUER_SUPPORTED {
		return prepare_epoch_path(path);
	} else {
		return null;
	}
}

#scope_file

#if TEST_HOOKS && OS == .WINDOWS {
	#scope_module
	// Traces native issuer operations so tests can tell a read from a durable epoch replacement.
	Epoch_File_Attempt :: enum {
		LOCK_OPEN;		// Open the file used to serialise epoch issuers.
		READ_OPEN;		// Open the existing issuer state for reading.
		SIZE;			// Query the size before reading issuer bytes.
		READ;			// Read the issuer record bytes.
		STAGING_OPEN;	// Open the temporary issuer record for writing.
		WRITE;			// Write the next issuer record to staging.
		FLUSH;			// Flush the staged issuer record.
		REPLACE;		// Replace the issuer state with the staged record.
	}
	test_epoch_file_attempt: (operation: Epoch_File_Attempt, path: *u16, replacement: *u16);
	#scope_file
}

#if OS == .WINDOWS {
	Epoch_Path :: *u16;

	MOVEFILE_REPLACE_EXISTING	:: 0x1;
	MOVEFILE_WRITE_THROUGH		:: 0x8;
	ERROR_SHARING_VIOLATION		:: 0x20;

	prepare_epoch_path :: (path: string) -> Epoch_Path {
		if !path.count || path.count > 0x7FFFFFFF || find_index_from_left(path, 0) >= 0 {
			return null;
		}


		count := MultiByteToWideChar(CP_UTF8, 0, path.data, xx path.count, null, 0);
		if count <= 0 {
			return null;
		}


		ok, units := try_output_array(context.allocator, count.(s64) + 1, u16);
		if !ok {
			return null;
		}


		if MultiByteToWideChar(CP_UTF8, 0, path.data, xx path.count, units.data, count) != count {
			free(units.data);
			return null;
		}


		return units.data;
	}

	MoveFileExW :: (existing: *u16, replacement: *u16, flags: u32) -> BOOL #foreign kernel32;
	// Share mode 0 is the exclusive lock; closing the handle releases it:
	acquire_epoch_lock :: (path: Epoch_Path) -> (failure: Epoch_Failure, lock: HANDLE) {
		attempts := EPOCH_LOCK_ATTEMPTS;
		share: u32 = 0;
		#if TEST_HOOKS {
			attempts = epoch_test_hooks.lock_attempts;
			if epoch_test_hooks.shared_lock {
				share = FILE_SHARE_READ | FILE_SHARE_WRITE;
			}
		}

		for 1..attempts {
			#if TEST_HOOKS {
				if test_epoch_file_attempt {
					test_epoch_file_attempt(.LOCK_OPEN, path, null);
				}
			}

			lock := CreateFileW(path, FILE_GENERIC_READ | FILE_GENERIC_WRITE, share, null, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
			if lock != INVALID_HANDLE_VALUE {
				return .NONE, lock;
			}


			if GetLastError() != ERROR_SHARING_VIOLATION {
				return .IO_ERROR, INVALID_HANDLE_VALUE;
			}


			sleep_milliseconds(EPOCH_LOCK_RETRY_MILLISECONDS);
		}


		return .LOCK_UNAVAILABLE, INVALID_HANDLE_VALUE;
	}

	release_epoch_lock :: (lock: HANDLE) {
		CloseHandle(lock);
	}

	// `MOVEFILE_WRITE_THROUGH` makes the directory entry durable, so `directory` needs no separate flush.
	// Scanners such as antivirus briefly open the new file without delete sharing, so retry those transient denials while still holding the lock.
	replace_epoch_file :: (staging_path: Epoch_Path, epoch_path: Epoch_Path, directory: Epoch_Path) -> bool {
		for 1..EPOCH_LOCK_ATTEMPTS {
			#if TEST_HOOKS {
				if test_epoch_file_attempt {
					test_epoch_file_attempt(.REPLACE, staging_path, epoch_path);
				}
			}

			if MoveFileExW(staging_path, epoch_path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) {
				return true;
			}


			error := GetLastError();
			if error != ERROR_ACCESS_DENIED && error != ERROR_SHARING_VIOLATION {
				return false;
			}


			sleep_milliseconds(EPOCH_LOCK_RETRY_MILLISECONDS);
		}


		return false;
	}

	// A missing file reads as empty; anything over the bound or unreadable is an error rather than a truncated read:
	read_small_file :: (path: Epoch_Path, storage: []u8) -> (failure: Epoch_Failure, contents: string) {
		#if TEST_HOOKS {
			if test_epoch_file_attempt {
				test_epoch_file_attempt(.READ_OPEN, path, null);
			}
		}

		handle := CreateFileW(path, FILE_GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
		if handle == INVALID_HANDLE_VALUE {
			return
				ifx GetLastError() == ERROR_FILE_NOT_FOUND
					then .NONE
					else .IO_ERROR,
				"";
		}


		defer CloseHandle(handle);

		#if TEST_HOOKS {
			if test_epoch_file_attempt {
				test_epoch_file_attempt(.SIZE, path, null);
			}
		}

		size: LARGE_INTEGER;
		if !GetFileSizeEx(handle, *size) || size.QuadPart < 0 || size.QuadPart > EPOCH_FILE_MAXIMUM_BYTES {
			return .MALFORMED_FILE, "";
		}


		if !size.QuadPart {
			return .MALFORMED_FILE, "";
		}


		buffer := string.{data = storage.data, count = size.QuadPart};
		read: DWORD;
		#if TEST_HOOKS {
			if test_epoch_file_attempt {
				test_epoch_file_attempt(.READ, path, null);
			}
		}

		if !ReadFile(handle, buffer.data, xx buffer.count, *read) || read != xx buffer.count {
			return .IO_ERROR, "";
		}


		return .NONE, buffer;
	}

	write_flushed_file :: (path: Epoch_Path, text: string) -> bool {
		#if TEST_HOOKS {
			if test_epoch_file_attempt {
				test_epoch_file_attempt(.STAGING_OPEN, path, null);
			}
		}

		handle := CreateFileW(path, FILE_GENERIC_WRITE, 0, null, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
		if handle == INVALID_HANDLE_VALUE {
			return false;
		}


		defer CloseHandle(handle);

		written: DWORD;
		#if TEST_HOOKS {
			if test_epoch_file_attempt {
				test_epoch_file_attempt(.WRITE, path, null);
			}
		}

		if !WriteFile(handle, text.data, xx text.count, *written, null) || written != xx text.count {
			return false;
		}


		#if TEST_HOOKS {
			if test_epoch_file_attempt {
				test_epoch_file_attempt(.FLUSH, path, null);
			}
		}

		return !!FlushFileBuffers(handle);
	}
} else #if OS == .LINUX || OS == .MACOS {
	Epoch_Path :: *u8;

	epoch_libc :: #library,system "libc";

	EPOCH_FILE_MODE :: S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH;

	prepare_epoch_path :: (path: string) -> Epoch_Path {
		if path.count <= 0 || path.count == S64_MAX || find_index_from_left(path, 0) >= 0 {
			return null;
		}


		ok, bytes := try_output_array(context.allocator, path.count + 1, u8);
		if !ok {
			return null;
		}


		memcpy(bytes.data, path.data, path.count);
		return bytes.data;
	}

	// Linux bindings only declare the `flock` struct, so bind the function under another name:
	epoch_flock :: (fd: s32, operation: s32) -> s32 #foreign epoch_libc "flock";
	// `flock` excludes other open descriptions, including threads of this process; `O_CLOEXEC` keeps children from inheriting the lock:
	acquire_epoch_lock :: (path: Epoch_Path) -> (failure: Epoch_Failure, descriptor: s32) {
		fd := open(path, O_RDWR | O_CREAT | O_CLOEXEC, EPOCH_FILE_MODE);
		if fd < 0 {
			return .IO_ERROR, -1;
		}


		attempts := EPOCH_LOCK_ATTEMPTS;
		#if TEST_HOOKS {
			attempts = epoch_test_hooks.lock_attempts;
			if epoch_test_hooks.shared_lock {
				return .NONE, fd;
			}
		}


		for 1..attempts {
			if !epoch_flock(fd, LOCK_EX | LOCK_NB) {
				return .NONE, fd;
			}


			error := errno();
			if error != EWOULDBLOCK && error != EINTR {
				close(fd);
				return .IO_ERROR, -1;
			}


			sleep_milliseconds(EPOCH_LOCK_RETRY_MILLISECONDS);
		}


		close(fd);
		return .LOCK_UNAVAILABLE, -1;
	}

	release_epoch_lock :: (fd: s32) {
		close(fd);
	}

	// macOS `fsync` does not flush the drive cache; `F_FULLFSYNC` does, but some filesystems reject it:
	flush_descriptor :: (fd: s32) -> bool {
		#if OS == .MACOS {
			if fcntl(fd, F_FULLFSYNC) != -1 {
				return true;
			}
		}


		return fsync(fd) == 0;
	}

	// `rename` replaces atomically; flushing the directory makes the new entry durable:
	replace_epoch_file :: (staging_path: Epoch_Path, epoch_path: Epoch_Path, directory: Epoch_Path) -> bool {
		if rename(staging_path, epoch_path) {
			return false;
		}


		directory_fd := open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
		if directory_fd < 0 {
			return false;
		}


		defer close(directory_fd);

		return flush_descriptor(directory_fd);
	}

	// A missing file reads as empty; anything over the bound or unreadable is an error rather than a truncated read:
	read_small_file :: (path: Epoch_Path, storage: []u8) -> (failure: Epoch_Failure, contents: string) {
		fd := open(path, O_RDONLY | O_CLOEXEC);
		if fd < 0 {
			return
				ifx errno() == ENOENT
					then .NONE
					else .IO_ERROR,
				"";
		}


		defer close(fd);

		// One byte past the bound detects oversized files without `fstat`:
		buffer := storage.(string);
		total: s64;
		while total < buffer.count {
			got := read(fd, buffer.data + total, xx (buffer.count - total));
			if got < 0 {
				if errno() == EINTR {
					continue;
				}


				return .IO_ERROR, "";
			}


			if !got {
				break;
			}


			total += got;
		}


		if !total || total > EPOCH_FILE_MAXIMUM_BYTES {
			return .MALFORMED_FILE, "";
		}


		buffer.count = total;
		return .NONE, buffer;
	}

	write_flushed_file :: (path: Epoch_Path, text: string) -> bool {
		fd := open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, EPOCH_FILE_MODE);
		if fd < 0 {
			return false;
		}


		defer close(fd);

		written: s64;
		while written < text.count {
			count := write(fd, text.data + written, xx (text.count - written));
			if count < 0 {
				if errno() == EINTR {
					continue;
				}


				return false;
			}


			written += count;
		}


		return flush_descriptor(fd);
	}
}
