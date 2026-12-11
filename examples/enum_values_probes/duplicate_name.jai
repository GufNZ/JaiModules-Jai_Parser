// Isolates the duplicate member-name diagnostic from duplicate-value behavior.
E :: enum {
	A;
	A;
}
main :: () { x := E.A; }
