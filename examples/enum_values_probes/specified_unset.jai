// Isolates the missing-value diagnostic when #specified forbids implicit members.
E :: enum u8 #specified {
	A :: 1;
	B;
}
main :: () { x := E.A; }
