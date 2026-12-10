#if TEST_HOOKS {
	test_store_read_open_file :: store_read_open_file;
	test_store_open_file_identity :: store_open_file_identity;
	test_store_same_file :: store_same_file;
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
