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
	NOT_RUN;	// No run was attempted for this case.
	BLOCKED;	// A prerequisite prevented the case from running.
	PASS;		// The observed outcome matched the acceptance claim.
	FAIL;		// The observed outcome did not match the claim.
	DEFERRED; // The claim belongs to work beyond the initial scope.
	EXCLUDED; // The claim is outside the acceptance contract.
}

VERDICT_COUNT :: #run enum_names(Verdict).count;

// Classifies acceptance cases by the part of the cache contract they exercise.
Case_Scope :: enum u8 {
	INITIAL_FEATURE;	// The initial profile must demonstrate the feature.
	INITIAL_REJECTION; // The initial profile must demonstrate honest refusal.
	DEFERRED_FEATURE;	// A later profile may support the feature.
	EXCLUDED_CLAIM;		// The ledger does not qualify this claim.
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
	{id = "A13.production-host",		scope = .DEFERRED_FEATURE, verdict = .DEFERRED, note = "The future production adapter must demonstrate watcher and source exclusion, and VCS exclusion or explicit acknowledgement before first creation"},
	{id = "A13.windows-default-root",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Confirmed Windows placement provisions the private project-relative cache from a different CWD; unconfirmed or disabled opens leave it absent; an unrelated occupant is preserved and a committed head reopens"},
	{id = "A13.windows-harness-source",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Explicit disk and overlay events reject the default cache path and tested Windows spelling variants; ordinary source remains admissible"},
	{id = "A13.windows-touched-paths",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent project-root inventory permits only the source and VCS sentinels, epoch files and managed directory; both sentinels remain byte-identical"},
	{id = "A13.windows-override",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Native policy opens a private existing override, rejects a broad ACL, and never creates a missing override or falls back to the default root"},
	{id = "A1.W2.snapshot",				scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent fresh-owned snapshot comparison over 86 frozen W2 files on x64 and optimised LLVM"},
	{id = "A1.W3.snapshot",				scope = .INITIAL_FEATURE, verdict = .PASS, note = "Independent fresh-owned snapshot comparison over 118 W3 files on x64 and optimised LLVM, with a matching run manifest and generated bindings separate"},
	{id = "A12.limit-negotiation",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Foundations test_limits and test_ledger: defaults, zero, malformed/minimum limits, exact/one-over and atomic charges; not resident eviction"},
	{id = "A12.source-readmission",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Worker retained-source budget vector: reset preserves the old lease charge; final release permits a new reported oversized source on x64 and optimised LLVM"},
	{id = "A12.retained-source",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Hard ceiling, reported oversized admission, allocation rollback and protected second-request rejection"},
	{id = "A12.store-limit-negotiation",scope = .INITIAL_FEATURE, verdict = .PASS, note = "Authored vectors cover omitted, explicit unset, zero, positive, technical ceiling and malformed requests for every store limit field, plus one-over wire depth on Windows x64 and optimised LLVM"},
	{id = "S7.over-quota-cleanup",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Automatic pressure cleanup reclaims eligible over-quota staging without changing a protected recovery or the committed head. The write still obeys its configured quota; the old scan limit fails the cleanup check (Windows x64 and optimised LLVM)"},
	{id = "S7.S8.store-mutations",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Authored native staging and rename sequences match exact targets and distinguish collisions from precondition failures. Both disabled selectors and eight fallback cases attempt no staging mutation, collection delete or rename on either Windows backend or quota mode"},
	{id = "S7.S8.store-reads",			scope = .INITIAL_FEATURE, verdict = .PASS, note = "Native read checks match authored handle, metadata order, rewind and requested bytes; invalid sizes and rejected allocation do not reach the data read. Disabled sessions and fallback after recovery lookup attempt no store metadata, enumeration, rewind or data read on either Windows backend or quota mode"},
	{id = "S7.A10.collection-delete",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "Native collection delete attempts match contained parent/file handles and removed-file count. Rejected inventories attempt no deletion; eligible former staging is deleted and protected recovery remains readable on both Windows backends and quota modes"},
	{id = "S7.A10.expiry-rejection",	scope = .INITIAL_FEATURE, verdict = .PASS, note = "A valid expiry selector rejects session admission with a store capability error before any native store open or writer epoch call. Exact committed head and recovery bytes remain unchanged on both Windows backends and quota modes"},
	{id = "S7.S8.harness-epoch-io",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Authored operation and path ledger observes Windows harness identity reservations (including the absent initial epoch read-open) and writer reuse; no extra issuer work during source submission or shutdown. Both backends and quotas passed"},
	{id = "S8.A13.harness-source-opens",scope = .INITIAL_FEATURE, verdict = .PASS, note = "Harness Windows root probes and source open attempts match authored paths, including a failed missing-source open. Cache aliases never enter the source open path. Both backends and quotas passed; no watcher is exercised"},
	{id = "S7.S8.session-host-io",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Both disabled selectors and eight rejected-store cases attempt no harness root probe or source open from session admission through shutdown. The separate harness fixture attains real root and source opens; direct fixture I/O and store operations are accounted for separately"},
	{id = "A11.T8.source-opens",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Reserved semantic and evaluation queries create no task, result or waiter and attempt no harness source open. A subsequent positive control opens the same editor path once; the distinct disk and overlay bytes remain exact"},
	{id = "V6.member-order",			scope = .INITIAL_FEATURE, verdict = .PASS, note = "Native traces attain a later member's completed index while the first member is held. The ticket stays pending and the old head unchanged until aggregation; failure and supersession do not publish partial syntax (Windows x64 and optimised LLVM)"},
	{id = "V8.delayed-capture",			scope = .INITIAL_FEATURE, verdict = .PASS, note = "A stale captured disk batch changes no frontier and attempts no host source open. A native sharing denial stages no event or context; retry on the same batch captures the source. Exactly two read-open attempts match the authored path through shutdown (Windows deterministic, native x64 and optimised LLVM)"},
	{id = "X3.issued-attempt",			scope = .INITIAL_FEATURE, verdict = .PASS, note = "Replacement uses the next checked operation token; an actual retired token replayed against the replacement is rejected without consuming its mailbox. Constant attempts fail the issuance check (Windows x64 and optimised LLVM)"},
	{id = "X3.mailbox-session",			scope = .INITIAL_FEATURE, verdict = .PASS, note = "A live mailbox routed to another live session is rejected before consumption and still publishes in its owning session. Removing the owner check fails the fixture; final code passes on Windows x64 and optimised LLVM"},
	{id = "S7.disabled-selectors",		scope = .INITIAL_FEATURE, verdict = .PASS, note = "Registered opt-out and explicit disable restore retained bytes without attaching a store or reserving a writer epoch; head and inventory remain unchanged in both quota modes on Windows x64 and optimised LLVM"},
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
				case "A1";
					note = "Fresh-owned and authored snapshot oracles cover source, token/value/flag, node span, recovery, diagnostics and declaration index. Ownership and malformed-projection controls pass, with 310 observed routes, 12 compiler-only dispositions and no undispositioned gaps (Windows x64 and optimised LLVM)";
				case "A2";
					note = "Provider and host fixtures distinguish disk and overlay branches, sequential edits, unknown/absent/unavailable bytes and context binding. Authored batch/frontier checks reject a stale member in each position; worker allocation-fault sweeps verify staged rollback and retained input (Windows x64 and optimised LLVM)";
				case "A3";
					note = "Authored encodings, exact context and producer binding, issuer rollback/fork and concurrent reservation, counter exhaustion and rejected stale generations/attempts pass on Windows x64 and optimised LLVM";
				case "A4";
					note = "Accepted event and native store checks distinguish installation from content revisions, preserve the newer equal-byte overlay, and keep failed reset recovery detached. Successful reset reopens without recovery; restore requires current admission and fresh host confirmation (T3/T4, S3/S6 and V1)";
				case "A5";
					note = "Coordinator joins pending and published candidates with distinct operation identities and reads the exact selected world. Native traces and worker attempt ledgers cover independent aggregate completion, stale/duplicate delivery and supersession with retained old results (Windows x64 and optimised LLVM)";
				case "A6";
					note = "Coordinator response and borrowed accessor vectors, independent completion records and worker wait barriers cover retained terminal results, failed-copy drain retry, callback re-entry and required/optional priority controls (Windows x64 and optimised LLVM)";
				case "A7";
					note = "Reserved and repeated shutdown pass with ordinary quotas full; held provider, compute and store operations outlive deadlines without reporting stopped. Retained children survive final session release, owner accounting balances, and stopped recovery lookup makes no guarded native store attempt (Windows x64 and optimised LLVM)";
				case "A8";
					note = "Independent canonical fixtures cover all seven record kinds, active field and exact-bound checks, corrupt-but-rehashed values, rejected allocation and missing or invalid linked records; the native store reconstructs only a valid committed graph (Windows x64 and optimised LLVM)";
				case "A9";
					note = "Authored commit identities and fresh-process raw graphs distinguish interrupted bootstrap, exact predecessor/proposal, idempotent replay and receipt loss. Stale writers and conflicting sequences reject; accepted reset and denied reset produce their distinct committed outcomes (T4, S2/S3/S6; process atomicity only)";
				case "A10";
					note = "Native read-pin and inventory vectors preserve protected and unknown files, reject unsupported expiry before store access, verify action-bound maintenance confirmations and stale observations, and reconcile partial or interrupted quarantine and reinitialisation (Windows x64 and optimised LLVM; initial profile)";
				case "A15";
					note = "P1, P2, P4 and P5 qualified on the approved Windows profile; P3 deferred";
				case "T1";
					note = "Overlay and leased prior syntax match fresh parses and diagnostic summaries; semantic query is unsupported (Windows trace run kRC0xZ)";
				case "T2";
					note = "Stale base and invalid range reject without changing the frontier or world; full replacement succeeds (Windows trace run kRC0xZ)";
				case "T3";
					note = "Late save acknowledgement updates disk without discarding the newer equal-byte overlay (Windows trace run kRC0xZ)";
				case "T4";
					note = "Confirmed reset selects current disk; native shutdown publishes the exact reset frontier and a fresh reader finds no recovery. Reopened host selects disk until a separately confirmed restore (Windows x64 and optimised LLVM, real workers)";
				case "T5";
					note = "Overlapping A/B leases stay exact after world and ticket release, and freed generations reject after slot reuse. Explicit store maintenance removes recovery backing; the detached copy supports confirmed fresh reconstruction with persistence disabled (Windows x64 and optimised LLVM, real workers)";
				case "T6";
					note = "Shared diagnostic work survives one caller cancellation; duplicate delivery and cancelled acquisition reject (Windows trace run kRC0xZ)";
				case "T7";
					note = "A newer frontier supersedes pending updates and cancels shared obsolete queries without rewriting caller cancellation; producer input stays exact until return, a retained result survives, and no successor query is issued automatically (Windows deterministic, x64 and optimised LLVM)";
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
				case "X2";
					note = "Worker and trace suites cover both caller/completion and supersession/completion orders, exact waiter outcomes, one shared successor attempt, and allocator-observed once-only retirement. Precedence, skipped-stop and premature-release controls are detected (Windows x64 and optimised LLVM)";
				case "X4";
					note = "Reentrant host dispatch defers nested delivery, detects guard bypass, and does not redeliver callback failures with or without result transfer; transferred bytes survive shutdown, with balanced teardown (Windows x64 and optimised LLVM)";
				case "X3";
					note = "Queued public and physical task slot reuse rejects old generations, obsolete attempts and foreign mailboxes without losing live delivery. An active callback releases its waiter, rejects stale lookup and still reads the delivered identity and an independent retained result (Windows x64 and optimised LLVM)";
				case "X5";
					note = "Exact live count and byte pressure preserves accepted source, leased worlds and pollable terminal outcomes. Mixed queued/reserved completions exhaust capacity; failed copies leave records intact, distinct outcomes drain once, and shutdown uses its reserved handle and job (Windows x64 and optimised LLVM, both quota modes)";
				case "X6";
					note = "Six distinct required tasks publish in authored FIFO order while source admission is held, then the released admission publishes. Optional promotion preserves required priority and the optional-first fault is detected (Windows x64 and optimised LLVM)";
				case "X7";
					note = "Both submission/quiescing orderings match independently predicted frontiers and preserve terminal tickets; repeated shutdown, published joins, late completion rejection and retained children pass on Windows x64 and optimised LLVM";
				case "X8";
					note = "A controlled deadline expires with provider, compute or store work held; shutdown remains draining and finishes without host polling once released. Retained results and reconciled head remain exact, final owner release is balanced, and no durable frontier is asserted (Windows x64 and optimised LLVM)";
				case "S1";
					note = "Authored wire vectors cover canonical byte chunks, scalar/schema and exact/one-over bounds; malformed input allocates nothing, injected allocation failures roll back, and invalid graphs fall back to fresh source (Windows x64 and optimised LLVM)";
				case "S2";
					note = "Fresh processes check missing or exact complete old/new roots at eight bootstrap and seven publication checkpoints including receipt loss; uncertain reconciliation preserves identical head bytes and reports no durable frontier (Windows x64 and optimised LLVM; process atomicity only)";
				case "S3";
					note = "Late save with a lost receipt preserves the accepted disk and newer byte-identical overlay projections independently; stale writer cannot replace the tombstone or change head bytes, same-sequence conflicts reject, and a second process is denied ownership (Windows x64 and optimised LLVM)";
				case "S4";
					note = "Paused recovery read preserves the protected file while collection waits and denies a second process ownership; copied source and context remain exact after session release and collection of the backing file (Windows x64 and optimised LLVM)";
				case "V6";
					note = "The single compute worker selects and acknowledges members separately, out of canonical order, into one mailbox. Premature delivery rejects, and required failure and supersession preserve the old head without rolling back accepted source. An exact retry publishes both members (Windows x64 and optimised LLVM, both quota modes)";
				case "V8";
					note = "Initial synchronous provider profile: stale capture rejects, a sharing denial rolls back and retries, and shutdown rejects late admission while retaining protected input until the held producer returns. Source bytes remain exact and duplicate compute delivery rejects. No asynchronous provider completion channel is admitted (Windows x64 and optimised LLVM)";
				case "S5";
					note = "Damaged roots and unknown, over-bound or hard-linked inventory fail closed without deleting candidates or mutating the outside sentinel; explicit repair rejects stale fingerprints and preserves quarantined bytes; fresh syntax remains usable (Windows x64 and optimised LLVM)";
				case "S6";
					note = "Denied reset selects live disk syntax without durable acknowledgement; restart under a changed producer offers exact prior recovery only after continuity attestation. Missing candidate/context records fail closed, and restore needs fresh confirmation and a current context (Windows x64 and optimised LLVM)";
				case "S7";
					note = "A pinned recovery read holds the pressure writer while live syntax publishes and a retained world survives shutdown. Pressure raises no durable frontier, preserves the committed head and recovery, and only eligible staging is reclaimed. Failed native deletion is accounted and retryable; expiry rejects before native opens. Both disabled selectors make no store attempts, and explicit offline inspection precedes reopening the same recovery candidate (Windows x64 and optimised LLVM, both quota modes)";
				case "S8";
					note = "Initial Windows store profile: foreign bindings, corrupt recovery, denied ownership or ACLs, and unsupported durability degrade without adopting unrelated data. Authored startup operands and record reads reconcile; junctions and stale root identities reject, and forged maintenance or commit preconditions cannot mutate state. Fresh syntax matches the editor input without source mutation or an unexpected launch in the bounded fallback windows (x64 and optimised LLVM, both quota modes)";
			}
			if note {
				verdict = .PASS;
			}

			if id == {
				case "A11";
					verdict = .PASS;
					note = "Owned capabilities and resolver/AST refusals match the supported profile. T8 and V2/V3/V8 preserve captured source and reject before task dispatch; the authored source-open control and reachable native call review bound source writes and launches (Windows x64 and optimised LLVM)";
				case "A12";
					verdict = .PASS;
					note = "Initial profile has no unprotected resident cache or optional store history. Retained source, owned syntax/diagnostics and atomic store publication each enforce one reported byte exception with protected denial and rollback or reconciliation; count, zero and technical limits still reject (Windows x64 and optimised LLVM)";
				case "A13";
					verdict = .PASS;
					note = "Initial Windows native placement and controlled host admission passed; production host integration is tracked separately";
				case "A14";
					verdict = .PASS;
					note = "Host capture, provider registration, worker ownership and native store fault tests reconcile independent source, registration, root and allocation state. Retry preserves accepted source, cleans up rejected writes and reconciles an installed head without replay (Windows x64 and optimised LLVM)";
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
	assert(!qualification_incomplete(cases));
	assert(REQUIREMENT_COVERAGE.count == FAMILIES[0].count);
	assert(cases[10].id == "A11" && cases[10].verdict == .PASS && cases[10].note);
	assert(cases[11].id == "A12" && cases[11].verdict == .PASS && cases[11].note);
	assert(cases[12].id == "A13" && cases[12].verdict == .PASS && cases[12].note);
	assert(cases[13].id == "A14" && cases[13].verdict == .PASS && cases[13].note);
	assert(DIRECT_EVIDENCE[0].id == "A13.production-host" && DIRECT_EVIDENCE[0].scope == .DEFERRED_FEATURE && DIRECT_EVIDENCE[0].verdict == .DEFERRED);
	assert(cases[28].id == "V6" && cases[28].verdict == .PASS && cases[28].note);
	assert(cases[30].id == "V8" && cases[30].verdict == .PASS && cases[30].note);
	assert(cases[0].id == "A1" && cases[0].verdict == .PASS);
	assert(cases[1].id == "A2" && cases[1].verdict == .PASS);
	assert(cases[2].id == "A3" && cases[2].verdict == .PASS);
	assert(cases[3].id == "A4" && cases[3].verdict == .PASS);
	assert(cases[4].id == "A5" && cases[4].verdict == .PASS);
	assert(cases[5].id == "A6" && cases[5].verdict == .PASS);
	assert(cases[6].id == "A7" && cases[6].verdict == .PASS);
	assert(cases[7].id == "A8" && cases[7].verdict == .PASS);
	assert(cases[8].id == "A9" && cases[8].verdict == .PASS);
	assert(cases[9].id == "A10" && cases[9].verdict == .PASS);
	assert(cases[14].id == "A15" && cases[14].verdict == .PASS);
	assert(cases[16].id == "T2" && cases[16].verdict == .PASS);
	assert(cases[17].id == "T3" && cases[17].verdict == .PASS);
	assert(cases[18].id == "T4" && cases[18].verdict == .PASS);
	assert(cases[19].id == "T5" && cases[19].verdict == .PASS);
	assert(cases[31].id == "X1" && cases[31].verdict == .PASS);
	assert(cases[33].id == "X3" && cases[33].verdict == .PASS);
	assert(cases[34].id == "X4" && cases[34].verdict == .PASS);
	assert(cases[22].id == "T8" && cases[22].verdict == .PASS);
	assert(cases[39].id == "S1" && cases[39].verdict == .PASS);
	assert(cases[41].id == "S3" && cases[41].verdict == .PASS);
	assert(cases[42].id == "S4" && cases[42].verdict == .PASS);
	assert(cases[40].id == "S2" && cases[40].verdict == .PASS);
	assert(cases[43].id == "S5" && cases[43].verdict == .PASS);
	assert(cases[44].id == "S6" && cases[44].verdict == .PASS);
	assert(cases[45].id == "S7" && cases[45].verdict == .PASS && cases[45].note);
	assert(cases[46].id == "S8" && cases[46].verdict == .PASS && cases[46].note);
	assert(cases[37].id == "X7" && cases[37].verdict == .PASS);
	assert(cases[38].id == "X8" && cases[38].verdict == .PASS);
	assert(cases[21].id == "T7" && cases[21].verdict == .PASS);
	assert(cases[32].id == "X2" && cases[32].verdict == .PASS);
	assert(cases[36].id == "X6" && cases[36].verdict == .PASS);
	assert(tally_ledger(cases)[Verdict.PASS] == DIRECT_EVIDENCE.count + 46);
	for REQUIREMENT_COVERAGE {
		assert(it.id == cases[it_index].id && it.boundary.count && it.evidence.count);
	}
	cases[0].verdict = .FAIL;
	assert(ledger_failed(tally_ledger(cases)));
	cases[0].verdict = .BLOCKED;
	assert(ledger_failed(tally_ledger(cases)));
	cases[0].verdict = .NOT_RUN;
	assert(qualification_incomplete(cases));
	cases[0].verdict = .PASS;
	assert(!ledger_failed(tally_ledger(cases)));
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
	verdicts := arguments.count == 2 && arguments[1] == "--verdicts";
	if arguments.count != 1 && !strict && !verdicts {
		print("Usage: cache_acceptance [--self-test | --require-complete | --verdicts]\n");
		exit(2);
	}

	mark := get_temporary_storage_mark();
	defer set_temporary_storage_mark(mark);

	cases := build_ledger();
	defer array_free(cases);

	if verdicts {
		print("cache-acceptance-verdicts/1\n");
		for cases {
			print("%\t%\t%\n", it.id, it.scope, it.verdict);
		}
		return;
	}


	tally := tally_ledger(cases);
	print("Requirement boundaries and candidate evidence (not verdicts):\n");
	for REQUIREMENT_COVERAGE {
		print("  %: % [%]\n", it.id, it.boundary, it.evidence);
	}
	for cases {
		if it.verdict == .FAIL || it.verdict == .BLOCKED || (strict && it.verdict == .NOT_RUN) || (it.verdict == .DEFERRED && it.note) {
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
