#if TEST_HOOKS {
	test_store_read_open_file :: store_read_open_file;
	test_store_open_file_identity :: store_open_file_identity;
	test_store_same_file :: store_same_file;
	test_store_acquire_owner_lock :: store_acquire_owner_lock;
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
	IO_ERROR;
}

store_acquire_owner_lock :: (trusted_root: HANDLE) -> (failure: Store_Lock_Failure, lock: HANDLE) {
	root_ok, root_identity := store_open_file_identity(trusted_root);
	if !root_ok {
		return .IO_ERROR, INVALID_HANDLE_VALUE;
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

STORE_FILE_OPEN_IF					:: 3;
STORE_FILE_SYNCHRONOUS_IO_NONALERT	:: 0x20;
STORE_FILE_NON_DIRECTORY_FILE		:: 0x40;
STORE_FILE_OPEN_REPARSE_POINT		:: 0x00200000;
STORE_STATUS_SHARING_VIOLATION		:: 0xC0000043;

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
