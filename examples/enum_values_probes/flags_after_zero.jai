// Probes implicit flag generation immediately after the zero sentinel.
F :: enum_flags {
	NONE :: 0;
	A;
}
main :: () { x := F.A; }
