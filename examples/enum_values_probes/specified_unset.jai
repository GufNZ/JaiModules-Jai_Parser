// Isolates the missing-value diagnostic when #specified forbids implicit members.
E :: enum u8 #specified {
	A :: 1; // Supply the required explicit value.
	B;		// Omit a value in a type that forbids generation.
}
main :: () { x := E.A; }
