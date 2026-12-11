// Isolates overflow when implicit generation advances past the largest u8 value.
E :: enum u8 {
	A :: 255;
	B;
}
main :: () { x := E.A; }
