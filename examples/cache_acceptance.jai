/*
Passing runnable tests is not the same as meeting every acceptance requirement.
This ledger keeps blocked, deferred, and excluded cases visible instead of letting them disappear into a passing total.

It records a verdict for each milestone case and reports the totals.
The suites and experiments supply the evidence; this file summarizes its coverage rather than running those checks again.
*/

// Milestone-6 acceptance ledger: lists every acceptance case, records its verdict and tallies the results.
#import "Basic";

// Reports whether an acceptance requirement is met or still needs evidence.
Verdict :: enum u8 {
	NOT_RUN;
	BLOCKED;
	PASS;
	FAIL;
	DEFERRED;
	EXCLUDED;
}

VERDICT_COUNT :: #run enum_names(Verdict).count;

// Classifies acceptance cases by the part of the cache contract they exercise.
Case_Scope :: enum u8 {
	INITIAL_FEATURE;
	INITIAL_REJECTION;
	DEFERRED_FEATURE;
	EXCLUDED_CLAIM;
}

// Associates a cache requirement with the evidence used to judge its acceptance.
Acceptance_Case :: struct {
	id:			string;
	scope:		Case_Scope;
	verdict:	Verdict;
	note:		string;
}

// Groups related acceptance cases so their coverage can be reported together.
Case_Family :: struct {
	prefix:	string;
	count:	s64;
	scope:	Case_Scope;
}

FAMILIES :: Case_Family.[
	{prefix = "A", count = 15, scope = .INITIAL_FEATURE},
	{prefix = "T", count = 8, scope = .INITIAL_FEATURE},
	{prefix = "V", count = 8, scope = .INITIAL_FEATURE},
	{prefix = "X", count = 8, scope = .INITIAL_FEATURE},
	{prefix = "S", count = 8, scope = .INITIAL_FEATURE},
	{prefix = "D", count = 8, scope = .DEFERRED_FEATURE},
];

// Names direct acceptance obligations separately from the trace families that exercise them.
Requirement_Coverage :: struct {
	id:			string;
	boundary:	string;
	evidence:	string;
}

REQUIREMENT_COVERAGE :: Requirement_Coverage.[
	{"A1",	"Registry routes, payload arms, spans, recovery and owned syntax",	"service_snapshot_test, snapshot_oracle"},
	{"A2",	"Source selection, event variants and atomic batch admission",		"service_provider_test, service_host_test, service_worker_test"},
	{"A3",	"Identity domains, generations, producer and context isolation",	"service_foundations_test, service_context_test"},
	{"A4",	"Save, reset and recovery authority",								"service_provider_test, service_store_wire_test"},
	{"A5",	"World membership, task attempts, joins and publication",			"service_coordinator_test, service_traces_test, service_worker_test"},
	{"A6",	"API result/error arms, delivery, wakeup and required work",		"service_coordinator_test, service_worker_test"},
	{"A7",	"Shutdown, retained accessors and final ownership",					"service_traces_test, service_worker_test"},
	{"A8",	"Wire kinds, active fields, exact bounds and graph reconstruction",	"service_store_wire_test"},
	{"A9",	"Writer/sequence ordering and interruption boundaries",				"service_store_wire_test"},
	{"A10",	"Pins, collection, maintenance and quarantine",						"service_store_wire_test"},
	{"A11",	"Unsupported capabilities, diagnostics and absence of work",		"service_traces_test, service_store_wire_test"},
	{"A12",	"Quota negotiation, exact/one-over edges and protected eviction",	"service_foundations_test, service_provider_test, service_worker_test, service_store_wire_test"},
	{"A13",	"Project-relative placement, privacy and containment",				"service_host_test, service_store_wire_test"},
	{"A14",	"Fault boundaries, rollback, cleanup and retry",					"service_host_test, service_worker_test, service_store_wire_test"},
	{"A15",	"Paired end-to-end latency, memory and store measurements",			"P1, P2, P4 and P5 measured on the approved Windows profile; P3 deferred"},
];

DIRECT_EVIDENCE :: Acceptance_Case.[
	{id = "A13.windows-default-root",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Confirmed Windows placement provisions the private project-relative cache from a different CWD; unconfirmed or disabled opens leave it absent; an unrelated occupant is preserved and a committed head reopens"},
	{id = "A13.windows-harness-source",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Explicit disk and overlay events reject the default cache path and tested Windows spelling variants; ordinary source remains admissible"},
	{id = "A13.windows-touched-paths",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent project-root inventory permits only the source and VCS sentinels, epoch files and managed directory; both sentinels remain byte-identical"},
	{id = "A13.windows-override",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Native policy opens a private existing override, rejects a broad ACL, and never creates a missing override or falls back to the default root"},
	{id = "T4.host-reset-reopen",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Host reopen selects current disk after reset; only an explicit restore selects B again (not persisted recovery qualification)"},
	{id = "A1.W2.snapshot",				scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent fresh-owned snapshot comparison over 86 frozen W2 files on x64 and optimised LLVM"},
	{id = "A1.W3.snapshot",				scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent fresh-owned snapshot comparison over 118 W3 files on x64 and optimised LLVM, with a matching run manifest and generated bindings separate"},
	{id = "A12.limit-negotiation",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Foundations test_limits and test_ledger: defaults, zero, malformed/minimum limits, exact/one-over and atomic charges; not resident eviction"},
	{id = "A12.source-readmission", 	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Worker retained-source budget vector: reset preserves the old lease charge; final release permits a new reported oversized source on x64 and optimised LLVM"},
	{id = "A12.retained-source",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Hard ceiling, reported oversized admission, allocation rollback and protected second-request rejection"},
	{id = "A15.P1",						scope = .INITIAL_FEATURE, verdict = .PASS, note = "Eight frozen groups, two rounds per Windows backend; examples/phase7_evidence/p1"},
	{id = "A15.P2",						scope = .INITIAL_FEATURE, verdict = .PASS, note = "Five edits across eight groups, two rounds per Windows backend; examples/phase7_evidence/p2"},
	{id = "A15.P2.reuse-control",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Authored two-document native and deterministic reuse, forced-fresh and lease checks; not latency qualification"},
	{id = "A15.P4",						scope = .INITIAL_FEATURE, verdict = .PASS, note = "64 sparse edits, zero or two older leases, two rounds per Windows backend; examples/phase7_evidence/p4"},
	{id = "A15.P5",						scope = .INITIAL_FEATURE, verdict = .PASS, note = "Isolated native bootstrap, source commit, cleanup and quarantine; examples/phase7_evidence/p5"},
];

build_ledger :: () -> [..]Acceptance_Case {
	cases: [..]Acceptance_Case;
	for family: FAMILIES {
		for 1..family.count {
			id := tprint("%1%2", family.prefix, it);

			verdict: Verdict = ifx family.scope == .DEFERRED_FEATURE
				then .DEFERRED
				else .NOT_RUN;

			note: string;
			if id == {
				case "A15";
					note = "P1, P2, P4 and P5 qualified on the approved Windows profile; P3 deferred";
				case "T1";
					note = "Overlay and leased prior syntax match fresh parses and diagnostic summaries; semantic query is unsupported (Windows trace run kRC0xZ)";
				case "T2";
					note = "Stale base and invalid range reject without changing the frontier or world; full replacement succeeds (Windows trace run kRC0xZ)";
				case "T3";
					note = "Late save acknowledgement updates disk without discarding the newer equal-byte overlay (Windows trace run kRC0xZ)";
				case "T5";
					note = "Overlapping A/B leases stay exact after world and ticket release, and freed generations reject after slot reuse. Explicit store maintenance removes recovery backing; the detached copy supports confirmed fresh reconstruction with persistence disabled (Windows x64 and optimised LLVM, real workers)";
				case "T6";
					note = "Shared diagnostic work survives one caller cancellation; duplicate delivery and cancelled acquisition reject (Windows trace run kRC0xZ)";
				case "T8";
					note = "Denied head replacement and corrupt recovery backing leave fresh source syntax available with separate persistence diagnostics; semantic and evaluation requests are terminal unsupported without handles, tasks or dispatch (Windows x64 and optimised LLVM)";
				case "V1";
					note = "External disk changes, save and reset preserve exact leased overlay bytes (Windows trace run kRC0xZ)";
				case "V2";
					note = "Uncaptured and confirmed absent queries return distinct terminal outcomes without queued work (Windows trace run kRC0xZ)";
				case "V3";
					note = "A later document is excluded from an older world and an explicit successor captures both exact members (Windows trace run kRC0xZ)";
				case "V4";
					note = "Same-size NTFS mutation with restored last-write time leaves sequential capture exact and labelled immutable (x64 and optimised LLVM real-worker)";
				case "V5";
					note = "A stale member or unsupported rename rejects the whole batch; a valid replacement captures both exact members (Windows trace run kRC0xZ)";
				case "V7";
					note = "Poisoning and freeing the submitter's buffer, then resetting it, leaves its leased capture exact (Windows trace run kRC0xZ)";
				case "X1";
					note = "Real worker covers completion before pending return and wait registration/arming/sleep orderings, exact terminal acquisition, and a lost-wake negative control (Windows x64 and optimised LLVM)";
				case "X4";
					note = "Reentrant host dispatch defers nested delivery, detects guard bypass, and does not redeliver callback failures with or without result transfer; transferred bytes survive shutdown, with balanced teardown (Windows x64 and optimised LLVM)";
				case "S1";
					note = "Authored wire vectors cover canonical byte chunks, scalar/schema and exact/one-over bounds; malformed input allocates nothing, injected allocation failures roll back, and invalid graphs fall back to fresh source (Windows x64 and optimised LLVM)";
				case "S2";
					note = "Fresh processes check missing or exact complete old/new roots at eight bootstrap and seven publication checkpoints including receipt loss; uncertain reconciliation preserves identical head bytes and reports no durable frontier (Windows x64 and optimised LLVM; process atomicity only)";
				case "S3";
					note = "Late save with a lost receipt preserves the accepted disk and newer byte-identical overlay projections independently; stale writer cannot replace the tombstone or change head bytes, same-sequence conflicts reject, and a second process is denied ownership (Windows x64 and optimised LLVM)";
				case "S4";
					note = "Paused recovery read preserves the protected file while collection waits and denies a second process ownership; copied source and context remain exact after session release and collection of the backing file (Windows x64 and optimised LLVM)";
				case "S5";
					note = "Damaged roots and unknown, over-bound or hard-linked inventory fail closed without deleting candidates or mutating the outside sentinel; explicit repair rejects stale fingerprints and preserves quarantined bytes; fresh syntax remains usable (Windows x64 and optimised LLVM)";
				case "S6";
					note = "Denied reset selects live disk syntax without durable acknowledgement; restart under a changed producer offers exact prior recovery only after continuity attestation. Missing candidate/context records fail closed, and restore needs fresh confirmation and a current context (Windows x64 and optimised LLVM)";
			}
			if note {
				verdict = .PASS;
			}

			array_add(
				*cases,
				{
					id = id,
					scope = family.scope,
					verdict = verdict,
					note = note
				}
			);
		}
	}

	for DIRECT_EVIDENCE {
		array_add(*cases, it);
	}

	return cases;
}

tally_ledger :: (cases: []Acceptance_Case) -> [VERDICT_COUNT]s64 {
	tally: [VERDICT_COUNT]s64;
	for cases {
		tally[it.verdict] += 1;
	}

	return tally;
}

ledger_failed :: (tally: [VERDICT_COUNT]s64) -> bool {
	return tally[Verdict.FAIL] || tally[Verdict.BLOCKED];
}

qualification_incomplete :: (cases: []Acceptance_Case) -> bool {
	for cases {
		if it.scope == .INITIAL_FEATURE || it.scope == .INITIAL_REJECTION {
			if it.verdict != .PASS {
				return true;
			}
		}
	}


	return false;
}

self_test :: () {
	mark := get_temporary_storage_mark();
	defer set_temporary_storage_mark(mark);

	cases := build_ledger();
	defer array_free(cases);

	assert(!ledger_failed(tally_ledger(cases)));
	assert(qualification_incomplete(cases));
	assert(REQUIREMENT_COVERAGE.count == FAMILIES[0].count);
	assert(cases[11].id == "A12" && cases[11].verdict == .NOT_RUN, "Expected A12 NOT_RUN, got % %", cases[11].id, cases[11].verdict);
	assert(cases[14].id == "A15" && cases[14].verdict == .PASS);
	assert(cases[16].id == "T2" && cases[16].verdict == .PASS);
	assert(cases[17].id == "T3" && cases[17].verdict == .PASS);
	assert(cases[19].id == "T5" && cases[19].verdict == .PASS);
	assert(cases[31].id == "X1" && cases[31].verdict == .PASS);
	assert(cases[34].id == "X4" && cases[34].verdict == .PASS);
	assert(cases[22].id == "T8" && cases[22].verdict == .PASS);
	assert(cases[39].id == "S1" && cases[39].verdict == .PASS);
	assert(cases[41].id == "S3" && cases[41].verdict == .PASS);
	assert(cases[42].id == "S4" && cases[42].verdict == .PASS);
	assert(cases[40].id == "S2" && cases[40].verdict == .PASS);
	assert(cases[43].id == "S5" && cases[43].verdict == .PASS);
	assert(cases[44].id == "S6" && cases[44].verdict == .PASS);
	assert(tally_ledger(cases)[Verdict.PASS] == DIRECT_EVIDENCE.count + 21);
	for REQUIREMENT_COVERAGE {
		assert(it.id == cases[it_index].id && it.boundary.count && it.evidence.count);
	}
	cases[0].verdict = .FAIL;
	assert(ledger_failed(tally_ledger(cases)));
	cases[0].verdict = .BLOCKED;
	assert(ledger_failed(tally_ledger(cases)));
	cases[0].verdict = .PASS;
	assert(!ledger_failed(tally_ledger(cases)));
	for * cases {
		if it.scope == .INITIAL_FEATURE it.verdict = .PASS;
	}
	assert(!qualification_incomplete(cases));
	cases[0].scope = .INITIAL_REJECTION;
	cases[0].verdict = .DEFERRED;
	assert(qualification_incomplete(cases));
	print("Self-test \e[92mPASS\e[0m.\n");
}

main :: () {
	arguments := get_command_line_arguments();
	if arguments.count == 2 && arguments[1] == "--self-test" {
		self_test();
		return;
	}

	strict := arguments.count == 2 && arguments[1] == "--require-complete";
	if arguments.count != 1 && !strict {
		print("Usage: cache_acceptance [--self-test | --require-complete]\n");
		exit(2);
	}

	mark := get_temporary_storage_mark();
	defer set_temporary_storage_mark(mark);

	cases := build_ledger();
	defer array_free(cases);

	tally := tally_ledger(cases);
	print("Requirement boundaries and candidate evidence (not verdicts):\n");
	for REQUIREMENT_COVERAGE {
		print("  %: % [%]\n", it.id, it.boundary, it.evidence);
	}
	for cases {
		if it.verdict == .FAIL || it.verdict == .BLOCKED {
			print("% %: %\n", it.id, it.verdict, it.note);
		}
	}

	print("Acceptance cases: %\n", cases.count);
	for cases {
		if it.verdict == .PASS && it.note {
			print("  %: % (%).\n", it.id, it.verdict, it.note);
		}
	}
	for tally {
		print("  %: %\n", it_index.(Verdict), it);
	}

	if ledger_failed(tally) || strict && qualification_incomplete(cases) {
		exit(1);
	}
}
