// Isolates an out-of-range explicit member independently of implicit generation.
E :: enum u8 {
	A :: 256; // Explicit value one above the `u8` range.
}
main :: () { x := E.A; }
