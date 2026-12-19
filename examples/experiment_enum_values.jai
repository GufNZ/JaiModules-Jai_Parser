/*
Implicit enum values can depend on earlier explicit members, and flags have different sequencing rules.
Compiler evidence keeps the parser's model from assuming a rule that holds only for simple declarations.

The harness inspects Type_Info_Enum for authored cases and uses small standalone probes for declarations the compiler should reject.
These observations inform parser parity tests; the probes themselves remain minimal compiler inputs.
*/

// E14 probe: unset/specified enum and enum_flags member values, as reported by Type_Info_Enum.
#import "Basic";

INCLUDE_B :: true;
EXCLUDE_B :: false;

// Establishes the default sequence when every enum member is implicit.
E_Unset :: enum {
	A; // First implicit value.
	B; // First increment from the default.
	C; // Second increment from the default.
}

// Checks how explicit values in either direction affect the next implicit member.
E_Mixed :: enum {
	A;			// Default before any explicit assignment.
	B :: 10; // Jump forward in the sequence.
	C;			// Observe generation after the forward jump.
	D :: 5;		// Jump back to a lower value.
	E;			// Observe generation after the backward jump.
}

// Checks duplicate explicit values and the implicit member that follows them.
E_Repeated :: enum {
	A :: 3; // Establish an explicit value.
	B :: 3; // Repeat the value under a distinct name.
	C;		// Observe generation after the repeated value.
}

// Checks a later explicit value that duplicates a previously generated member.
E_Equal_Generated :: enum {
	A;		// Establish the default value.
	B;		// Generate the value the later explicit member repeats.
	C :: 1; // Repeat the generated value explicitly.
	D;		// Observe generation after the collision.
}

// Checks whether implicit generation avoids an earlier explicitly reserved value.
E_Generated_Hits_Specified :: enum {
	A :: 2; // Reserve a value the implicit sequence can reach.
	B :: 0; // Restart the sequence below the reserved value.
	C;		// Observe the first value after the restart.
	D;		// Test whether generation skips the reserved value.
}

// Checks implicit generation after negative explicit values in a signed enum.
E_Negative :: enum s32 {
	A :: -5; // Start the sequence below zero.
	B;			// Generate a value after a negative assignment.
	C :: -1; // Set the last negative value before zero.
	D;			// Check generation across the sign boundary.
}

// Checks whether a member can reference an earlier member and how generation continues afterward.
E_Reference :: enum {
	A :: 7; // Provide the referenced value.
	B :: A; // Refer to an earlier member instead of a literal.
	C;		// Observe generation after reference evaluation.
}

// Checks that an explicit constant expression participates in subsequent value generation.
E_Expression :: enum {
	A :: 1 << 3; // Supply a folded expression instead of a literal.
	B;				// Observe generation after folding.
}

// Checks how an enabled conditional member contributes to the generated sequence.
E_Conditional_Included :: enum {
	A; // Anchor the sequence outside the conditional.
	#if INCLUDE_B {
		B; // Consume a value because this branch is enabled.
	}
	C; // Observe generation after the included member.
}

// Checks that disabled conditional members do not consume generated values.
E_Conditional_Excluded :: enum {
	A; // Anchor the sequence outside the conditional.
	#if EXCLUDE_B {
		B; // Omitted by the disabled branch.
	}
	C; // Observe generation across the omitted member.
}

// Checks that implicit generation can reach the last representable u8 value.
E_U8_Edge :: enum u8 {
	A :: 254; // Anchor the sequence one below the type limit.
	B;			// Test the highest representable implicit value.
}

// Checks ordered and repeated explicit values when implicit generation is disabled.
E_Specified :: enum u8 #specified {
	A :: 9; // Explicit value above the later members.
	B :: 1; // Explicit value below its predecessor.
	C :: 1; // Explicit repeat, with no generated value involved.
}

// Establishes the default bit sequence when every flag is implicit.
F_Unset :: enum_flags {
	A; // First generated bit.
	B; // Second generated bit.
	C; // Third generated bit.
}

// Checks how explicitly assigned bits affect the implicit flags that follow.
F_Mixed :: enum_flags {
	A;			// Default bit before any explicit assignment.
	B :: 0x10; // Jump to a higher bit.
	C;			// Observe generation after the higher bit.
	D :: 0x2;	// Return to a lower bit.
	E;			// Observe generation after the lower bit.
}

// Checks duplicate explicit bits and the implicit flag that follows them.
F_Repeated :: enum_flags {
	A :: 0x4; // Establish a named bit.
	B :: 0x4; // Give the same bit a second name.
	C;			// Observe generation after the repeated bit.
}

// Checks an explicit bit that duplicates a previously generated flag.
F_Equal_Generated :: enum_flags {
	A;			// First generated bit.
	B;			// Generated bit repeated by the explicit assignment.
	C :: 0x2; // Repeat the generated bit explicitly.
	D;			// Observe generation after the collision.
}

// Checks an explicit zero sentinel followed by a single bit and an implicit flag.
F_Zero :: enum_flags {
	NONE :: 0; // Explicit empty flag set.
	A :: 0x1;	// First named bit after the empty set.
	B;			// Observe generation after the single bit.
}

// Checks a named bit combination constructed from earlier generated members.
F_Combination :: enum_flags {
	A;				// First bit included in the combination.
	B;				// Second bit included in the combination.
	C;				// Independent bit excluded from the combination.
	AB :: A | B; // Give the union of two existing bits its own name.
}

// Checks that a disabled conditional flag does not advance implicit bit generation.
F_Conditional_Excluded :: enum_flags {
	A; // Generate a bit before the conditional.
	#if EXCLUDE_B {
		B; // Omitted by the disabled branch.
	}
	C; // Observe bit generation across the omitted member.
}

dump :: ($T: Type) {
	info := type_info(T);
	print("%: flags=%", info.name, info.enum_type_flags);
	for info.names {
		print(" %=%", it, info.values[it_index]);
	}

	print("\n");
}

main :: () {
	dump(E_Unset);
	dump(E_Mixed);
	dump(E_Repeated);
	dump(E_Equal_Generated);
	dump(E_Generated_Hits_Specified);
	dump(E_Negative);
	dump(E_Reference);
	dump(E_Expression);
	dump(E_Conditional_Included);
	dump(E_Conditional_Excluded);
	dump(E_U8_Edge);
	dump(E_Specified);
	dump(F_Unset);
	dump(F_Mixed);
	dump(F_Repeated);
	dump(F_Equal_Generated);
	dump(F_Zero);
	dump(F_Combination);
	dump(F_Conditional_Excluded);
}
