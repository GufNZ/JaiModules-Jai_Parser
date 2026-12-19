// Probes implicit flag generation immediately after an explicitly combined value.
F :: enum_flags {
	A :: 0x3; // Start with two explicitly set bits.
	B;			// Probe generation immediately after the combination.
}
main :: () { x := F.A; }
