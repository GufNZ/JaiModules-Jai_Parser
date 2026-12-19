// Isolates overflow when implicit generation advances past the largest u8 value.
E :: enum u8 {
	A :: 255; // Use the highest value representable in `u8`.
	B;			// Generating the next value would exceed the range.
}
main :: () { x := E.A; }
