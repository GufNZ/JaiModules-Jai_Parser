#if TEST_HOOKS {
	test_store_read_open_file :: store_read_open_file;
	test_store_open_file_identity :: store_open_file_identity;
	test_store_same_file :: store_same_file;
	test_store_acquire_owner_lock :: store_acquire_owner_lock;
	test_store_write_staging :: store_write_staging;
}

#scope_module

Store_Read_Failure :: enum u8 {
	NONE;
	IO_ERROR;
	INVALID_SIZE;
	UNSAFE_FILE;
	OUT_OF_MEMORY;
}

Store_File_Attribute_Tag :: struct {
	attributes:		u32;
	reparse_tag:	u32;
}

Store_File_Identity :: struct {
	volume_serial:	u64;
	file_id:		[16]u8;
}

Store_Lock_Failure :: enum u8 {
	NONE;
	CONTENDED;
	UNSAFE_FILE;
	UNSUPPORTED_VOLUME;
	IO_ERROR;
}

store_check_open_root :: (root: HANDLE) -> (failure: Store_Lock_Failure, identity: Store_File_Identity) {
	standard: FILE_STANDARD_INFO;
	tag: Store_File_Attribute_Tag;
	if (
		!GetFileInformationByHandleEx(root, .FileStandardInfo, *standard, size_of(FILE_STANDARD_INFO))
		|| !GetFileInformationByHandleEx(root, .FileAttributeTagInfo, *tag, size_of(Store_File_Attribute_Tag))
	) {
		return .IO_ERROR, {};
	}


	if !standard.Directory || standard.DeletePending || (tag.attributes & FILE_ATTRIBUTE_REPARSE_POINT) {
		return .UNSAFE_FILE, {};
	}


	device: Store_Native_Volume_Device;
	io_status: Store_Native_IO_Status;
	if NtQueryVolumeInformationFile(root, *io_status, *device, size_of(Store_Native_Volume_Device), STORE_FILE_FS_DEVICE_INFORMATION) < 0 {
		return .IO_ERROR, {};
	}


	if device.kind != STORE_FILE_DEVICE_DISK || (device.characteristics & STORE_FILE_REMOTE_DEVICE) {
		return .UNSUPPORTED_VOLUME, {};
	}


	filesystem: [16]u16;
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
	status := NtCreateFile(
		*lock,
		FILE_GENERIC_READ | FILE_GENERIC_WRITE | STORE_SYNCHRONIZE,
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

Store_Staging_Failure :: enum u8 {
	NONE;
	INVALID;
	UNSAFE_DIRECTORY;
	COLLISION;
	IO_ERROR;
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
	name := Store_Native_Name.{length = size_of(type_of(filename)), maximum_length = size_of(type_of(filename)), buffer = filename.data};
	attributes := Store_Native_Object_Attributes.{
		length = size_of(Store_Native_Object_Attributes),
		root = directory,
		name = *name,
		flags = STORE_OBJ_CASE_INSENSITIVE | STORE_OBJ_DONT_REPARSE
	};

	file: HANDLE;
	io_status: Store_Native_IO_Status;
	status := NtCreateFile(
		*file,
		FILE_GENERIC_READ | FILE_GENERIC_WRITE | STORE_SYNCHRONIZE | STORE_DELETE,
		*attributes,
		*io_status,
		null,
		FILE_ATTRIBUTE_NORMAL,
		0,
		STORE_FILE_CREATE,
		STORE_FILE_SYNCHRONOUS_IO_NONALERT | STORE_FILE_NON_DIRECTORY_FILE | STORE_FILE_OPEN_REPARSE_POINT,
		null,
		0
	);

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
		if !WriteFile(file, bytes.data + offset, requested, *written, null) || written != requested {
			return .IO_ERROR, {};
		}


		offset += written;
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

store_write_staging_hex :: (destination: *u16, value: u64) {
	digits :: "0123456789ABCDEF";
	for 0..15 {
		destination[it] = digits[(value >> ((15 - it) * 4)) & 0xF];
	}
}

store_open_file_identity :: (handle: HANDLE) -> (ok: bool, identity: Store_File_Identity) {
	identity: Store_File_Identity;
	if !GetFileInformationByHandleEx(handle, .FileIdInfo, *identity, size_of(Store_File_Identity)) {
		return false, {};
	}


	return true, identity;
}

store_same_file :: (left: Store_File_Identity, right: Store_File_Identity) -> bool {
	return left.volume_serial == right.volume_serial && !memcmp(left.file_id.data, right.file_id.data, left.file_id.count);
}

store_open_file_size :: (handle: HANDLE) -> (failure: Store_Read_Failure, size: s64) {
	standard: FILE_STANDARD_INFO;
	tag: Store_File_Attribute_Tag;
	if (
		!GetFileInformationByHandleEx(handle, .FileStandardInfo, *standard, size_of(FILE_STANDARD_INFO))
		|| !GetFileInformationByHandleEx(handle, .FileAttributeTagInfo, *tag, size_of(Store_File_Attribute_Tag))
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
		if !ReadFile(handle, bytes.data + offset, requested, *copied) || copied != requested {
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

STORE_FILE_CREATE					:: 2;
STORE_FILE_OPEN_IF					:: 3;
STORE_FILE_FS_DEVICE_INFORMATION	:: 4;
STORE_FILE_DEVICE_DISK				:: 7;
STORE_FILE_SYNCHRONOUS_IO_NONALERT	:: 0x20;
STORE_FILE_NON_DIRECTORY_FILE		:: 0x40;
STORE_FILE_OPEN_REPARSE_POINT		:: 0x00200000;
STORE_STATUS_SHARING_VIOLATION		:: 0xC0000043;
STORE_STATUS_OBJECT_NAME_COLLISION	:: 0xC0000035;
STORE_FILE_REMOTE_DEVICE			:: 0x10;

Store_Native_Name :: struct {
	length:			u16;
	maximum_length:	u16;
	buffer:			*u16;
}

Store_Native_Object_Attributes :: struct {
	length:							u32;
	root:							HANDLE;
	name:							*Store_Native_Name;
	flags:							u32;
	security_descriptor:			*void;
	security_quality_of_service:	*void;
}

Store_Native_IO_Status :: struct {
	status_or_pointer:	*void;
	information:		u64;
}

Store_Native_Volume_Device :: struct {
	kind:				u32;
	characteristics:	u32;
}

store_ntdll :: #library,system "Ntdll";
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

store_kernel32 :: #library,system "Kernel32";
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
