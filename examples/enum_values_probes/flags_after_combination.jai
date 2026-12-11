// Probes implicit flag generation immediately after an explicitly combined value.
F :: enum_flags {
	A :: 0x3;
	B;
}
main :: () { x := F.A; }
