// Isolates overflow when the next implicit flag would exceed the underlying bit width.
F :: enum_flags u8 {
	A :: 0x80;
	B;
}
main :: () { x := F.A; }
