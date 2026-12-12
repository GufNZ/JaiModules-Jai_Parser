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
	{"A1", "Registry routes, payload arms, spans, recovery and owned syntax", "service_snapshot_test, snapshot_oracle"},
	{"A2", "Source selection, event variants and atomic batch admission", "service_provider_test, service_host_test, service_worker_test"},
	{"A3", "Identity domains, generations, producer and context isolation", "service_foundations_test, service_context_test"},
	{"A4", "Save, reset and recovery authority", "service_provider_test, service_store_wire_test"},
	{"A5", "World membership, task attempts, joins and publication", "service_coordinator_test, service_traces_test, service_worker_test"},
	{"A6", "API result/error arms, delivery, wakeup and required work", "service_coordinator_test, service_worker_test"},
	{"A7", "Shutdown, retained accessors and final ownership", "service_traces_test, service_worker_test"},
	{"A8", "Wire kinds, active fields, exact bounds and graph reconstruction", "service_store_wire_test"},
	{"A9", "Writer/sequence ordering and interruption boundaries", "service_store_wire_test"},
	{"A10", "Pins, collection, maintenance and quarantine", "service_store_wire_test"},
	{"A11", "Unsupported capabilities, diagnostics and absence of work", "service_traces_test, service_store_wire_test"},
	{"A12", "Quota negotiation, exact/one-over edges and protected eviction", "service_foundations_test, service_provider_test, service_worker_test, service_store_wire_test"},
	{"A13", "Project-relative placement, privacy and containment", "service_host_test, service_store_wire_test"},
	{"A14", "Fault boundaries, rollback, cleanup and retry", "service_host_test, service_worker_test, service_store_wire_test"},
	{"A15",	"Paired end-to-end latency, memory and store measurements",			"P1, P2, P4 and P5 measured on the approved Windows profile; P3 deferred"},
];

DIRECT_EVIDENCE :: Acceptance_Case.[
	{id = "S2.process-kill-reader", scope = .INITIAL_FEATURE, verdict = .PASS, note = "Eight bootstrap and seven commit checkpoints including receipt loss; fresh process checks missing/old/new head and validated manifest on Windows x64 and optimised LLVM"},
	{id = "T4.host-reset-reopen",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Host reopen selects current disk after reset; only an explicit restore selects B again (not persisted recovery qualification)"},
	{id = "A1.W2.snapshot",			scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent fresh-owned snapshot comparison over 86 frozen W2 files on x64 and optimised LLVM"},
	{id = "A1.W3.snapshot",			scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent fresh-owned snapshot comparison over 118 frozen W3 files on x64, with generated bindings separate"},
	{id = "A12.limit-negotiation",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Foundations test_limits and test_ledger: defaults, zero, malformed/minimum limits, exact/one-over and atomic charges; not resident eviction"},
	{id = "A12.source-readmission", scope = .INITIAL_FEATURE, verdict = .PASS, note = "Worker retained-source budget vector: reset preserves the old lease charge; final release permits a new reported oversized source on x64 and optimised LLVM"},
	{id = "A12.retained-source",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Hard ceiling, reported oversized admission, allocation rollback and protected second-request rejection"},
	{id = "A15.P1",					scope = .INITIAL_FEATURE, verdict = .PASS, note = "Eight frozen groups, two rounds per Windows backend; examples/phase7_evidence/p1"},
	{id = "A15.P2",					scope = .INITIAL_FEATURE, verdict = .PASS, note = "Five edits across eight groups, two rounds per Windows backend; examples/phase7_evidence/p2"},
	{id = "A15.P2.reuse-control",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Authored two-document native and deterministic reuse, forced-fresh and lease checks; not latency qualification"},
	{id = "A15.P4",					scope = .INITIAL_FEATURE, verdict = .PASS, note = "64 sparse edits, zero or two older leases, two rounds per Windows backend; examples/phase7_evidence/p4"},
	{id = "A15.P5",					scope = .INITIAL_FEATURE, verdict = .PASS, note = "Isolated native bootstrap, source commit, cleanup and quarantine; examples/phase7_evidence/p5"},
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
				case "T6";
					note = "Shared diagnostic work survives one caller cancellation; duplicate delivery and cancelled acquisition reject (Windows trace run kRC0xZ)";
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
			if it.verdict != .PASS return true;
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
	assert(tally_ledger(cases)[Verdict.PASS] == DIRECT_EVIDENCE.count + 11);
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
	print("Self-test PASS.\n");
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
	for tally {
		print("  %: %\n", it_index.(Verdict), it);
	}

	for cases {
		if it.verdict == .PASS && it.note {
			print("  %: % (%).\n", it.id, it.verdict, it.note);
		}
	}
	if ledger_failed(tally) || strict && qualification_incomplete(cases) {
		exit(1);
	}
}
