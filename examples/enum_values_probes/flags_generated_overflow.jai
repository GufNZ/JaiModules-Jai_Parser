// Isolates overflow when the next implicit flag would exceed the underlying bit width.
F :: enum_flags u8 {
	A :: 0x80; // Use the highest bit representable in `u8`.
	B;			// Generating the next bit would exceed the width.
}
main :: () { x := F.A; }
