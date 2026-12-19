// Isolates the duplicate member-name diagnostic from duplicate-value behavior.
E :: enum {
	A; // Establish the original member name.
	A; // Repeat the name to trigger the diagnostic.
}
main :: () { x := E.A; }
