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
	A;
	B;
	C;
}

// Checks how explicit values in either direction affect the next implicit member.
E_Mixed :: enum {
	A;
	B :: 10;
	C;
	D :: 5;
	E;
}

// Checks duplicate explicit values and the implicit member that follows them.
E_Repeated :: enum {
	A :: 3;
	B :: 3;
	C;
}

// Checks a later explicit value that duplicates a previously generated member.
E_Equal_Generated :: enum {
	A;
	B;
	C :: 1;
	D;
}

// Checks whether implicit generation avoids an earlier explicitly reserved value.
E_Generated_Hits_Specified :: enum {
	A :: 2;
	B :: 0;
	C;
	D;
}

// Checks implicit generation after negative explicit values in a signed enum.
E_Negative :: enum s32 {
	A :: -5;
	B;
	C :: -1;
	D;
}

// Checks whether a member can reference an earlier member and how generation continues afterward.
E_Reference :: enum {
	A :: 7;
	B :: A;
	C;
}

// Checks that an explicit constant expression participates in subsequent value generation.
E_Expression :: enum {
	A :: 1 << 3;
	B;
}

// Checks how an enabled conditional member contributes to the generated sequence.
E_Conditional_Included :: enum {
	A;
	#if INCLUDE_B {
		B;
	}
	C;
}

// Checks that disabled conditional members do not consume generated values.
E_Conditional_Excluded :: enum {
	A;
	#if EXCLUDE_B {
		B;
	}
	C;
}

// Checks that implicit generation can reach the last representable u8 value.
E_U8_Edge :: enum u8 {
	A :: 254;
	B;
}

// Checks ordered and repeated explicit values when implicit generation is disabled.
E_Specified :: enum u8 #specified {
	A :: 9;
	B :: 1;
	C :: 1;
}

// Establishes the default bit sequence when every flag is implicit.
F_Unset :: enum_flags {
	A;
	B;
	C;
}

// Checks how explicitly assigned bits affect the implicit flags that follow.
F_Mixed :: enum_flags {
	A;
	B :: 0x10;
	C;
	D :: 0x2;
	E;
}

// Checks duplicate explicit bits and the implicit flag that follows them.
F_Repeated :: enum_flags {
	A :: 0x4;
	B :: 0x4;
	C;
}

// Checks an explicit bit that duplicates a previously generated flag.
F_Equal_Generated :: enum_flags {
	A;
	B;
	C :: 0x2;
	D;
}

// Checks an explicit zero sentinel followed by a single bit and an implicit flag.
F_Zero :: enum_flags {
	NONE :: 0;
	A :: 0x1;
	B;
}

// Checks a named bit combination constructed from earlier generated members.
F_Combination :: enum_flags {
	A;
	B;
	C;
	AB :: A | B;
}

// Checks that a disabled conditional flag does not advance implicit bit generation.
F_Conditional_Excluded :: enum_flags {
	A;
	#if EXCLUDE_B {
		B;
	}
	C;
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
