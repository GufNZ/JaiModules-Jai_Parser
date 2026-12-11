// Isolates an out-of-range explicit member independently of implicit generation.
E :: enum u8 {
	A :: 256;
}
main :: () { x := E.A; }
