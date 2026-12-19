// Probes implicit flag generation immediately after the zero sentinel.
F :: enum_flags {
	NONE :: 0; // Start with the empty set of bits.
	A;			// Probe generation without an earlier single bit.
}
main :: () { x := F.A; }
