/*
Limits are part of admission, not something to check only after publication.
Keeping the resource categories separate lets a caller tell which commitment failed and lets the service account for work that has not yet committed.

This file negotiates bounds and keeps reservation accounting independent of the operations that allocate or publish.
Owners can return reservations on failure without treating unused capacity as a change to the session's logical state.
*/

// Limit negotiation and the reservation ledger (CACHE_CONTRACTS.md milestone 2 "Required Limit Negotiation", milestone 4 "Reservation Ledger").

// Names independently governed resources for limit negotiation and failure reporting.
Limit_Name :: enum u8 {
	VALUE_BYTES;				// Size of an individual value.
	SOURCE_BYTES;				// Size of an individual source payload.
	PATH_BYTES;					// Encoded size of an individual path.
	KEY_BYTES;					// Encoded size of an individual key.
	MESSAGE_BYTES;				// Size of an individual message.
	REQUEST_BYTES;				// Aggregate input bytes admitted for a request.
	BATCH_EVENTS;				// Number of events in one submitted batch.
	EDITS_PER_EVENT;			// Number of edits in a single event.
	CAPTURE_DOCUMENTS;			// Number of documents in one capture.
	RECORDS_PER_PAYLOAD;		// Number of records in one projected payload.
	ELEMENTS_PER_LIST;			// Number of elements in one list.
	NESTING_DEPTH;				// Depth of nested values or layouts.
	LIVE_HANDLES;				// Number of live handle registrations.
	PENDING_REGISTRATIONS;		// Number of registrations awaiting completion.
	COMPLETION_RECORDS;			// Number of queued completion records.
	RETAINED_SOURCE_BYTES;		// Bytes charged to retained source backing.
	OWNED_BYTES;				// Bytes charged to service-owned allocations.
	CONCURRENT_ACQUISITIONS;	// Acquisitions allowed to be active simultaneously.
	IN_FLIGHT_OPERATIONS;		// Operations admitted but not yet terminal.
}

LIMIT_COUNT :: #run enum_names(Limit_Name).count;

NO_CONFIGURED_QUOTA :: -1;

// Carries the effective resource ceilings used to admit and account for service work.
Limits :: struct {
	values: [LIMIT_COUNT]s64;
}

// Represents requested settings before the service resolves them into effective ceilings.
Limit_Request :: struct {
	values: [LIMIT_COUNT]s64 = #run no_quota_values();
}

#scope_file
no_quota_values :: () -> [LIMIT_COUNT]s64 {
	result: [LIMIT_COUNT]s64;
	for * result {
		it.* = NO_CONFIGURED_QUOTA;
	}

	return result;
}
#scope_export

// Distinguishes reasons a requested limit or resource charge cannot be accepted.
Limit_Failure :: enum u8 {
	NONE;				// The limit validation succeeded.
	INVALID_ARGUMENT;	// The request does not name a valid limit or value.
	LIMIT;				// The requested value does not fit the applicable bounds.
}

// Aggregate accounting: live + reserved + requested must stay within each effective limit:
// Tracks committed use separately from reservations for work that has not published yet.
// Charging both prevents overlapping preparation from each claiming the same remaining capacity; releasing a reservation on failure need not disturb any resource already live.
Resource_Ledger :: struct {
	limits:		Limits;
	live:		[LIMIT_COUNT]s64;
	reserved:	[LIMIT_COUNT]s64;
}

// Associates a charge amount with its resource so related ledger adjustments can be applied together.
Ledger_Amount :: struct {
	name:	Limit_Name;
	amount:	s64;
}

// `-1` selects the implementation ceiling; a configured value is clamped to the ceiling, and one below the safe minimum rejects rather than being raised:
negotiate_limits :: (request: Limit_Request, ceilings: Limits, minima: Limits) -> Limit_Failure, Limits, Limit_Name {
	effective: Limits;
	for request.values {
		name := it_index.(Limit_Name);
		if it < NO_CONFIGURED_QUOTA {
			return .INVALID_ARGUMENT, {}, name;
		}


		if it == NO_CONFIGURED_QUOTA {
			effective.values[it_index] = ceilings.values[it_index];
			continue;
		}


		if it < minima.values[it_index] {
			return .LIMIT, {}, name;
		}


		effective.values[it_index] = min(it, ceilings.values[it_index]);
	}


	return .NONE, effective, .VALUE_BYTES;
}

within_limit :: (limits: Limits, name: Limit_Name, value: s64) -> bool {
	return value >= 0 && value <= limits.values[name];
}

// Distinguishes immediate admission from reclaimable pressure and non-admissible charges.
Budget_Admission :: enum u8 {
	FITS;		// The charge fits without eviction.
	EVICT;		// The charge would fit after reclaiming eligible resources.
	OVERSIZED;	// The individual charge exceeds the budget.
	REJECTED;	// The charge cannot fit with the resources currently reclaimable.
}

// Records which budgets were under pressure without conflating independent resource pools.
Budget_Pressure :: enum_flags u8 {
	NONE					:: 0;	// No budget pressure.
	RETAINED_SOURCE_BYTES	:: 1;	// Retained source backing is under budget pressure.
	OWNED_BYTES				:: 2;	// A published syntax or diagnostics payload used the owned-byte exception.
}

budget_admission :: (
	configured: s64,
	ceiling: s64,
	used: s64,
	amount: s64,
	can_evict: bool,
	allow_oversized: bool,
	oversized_live: bool
) -> Budget_Admission {
	if configured < NO_CONFIGURED_QUOTA || used < 0 || used > ceiling || amount < 0 || amount > ceiling {
		return .REJECTED;
	}


	if amount > ceiling - used {
		if can_evict && used && configured > 0 {
			return .EVICT;
		}


		return .REJECTED;
	}


	if !amount || configured == NO_CONFIGURED_QUOTA || amount <= configured - used {
		return .FITS;
	}


	if configured <= 0 {
		return .REJECTED;
	}


	if can_evict && used {
		return .EVICT;
	}


	if allow_oversized && !oversized_live {
		return .OVERSIZED;
	}


	return .REJECTED;
}

// All-or-nothing: either every amount is reserved or none is:
// Aggregate repeated charges before checking limits.  Record nothing until every category fits so callers do not have to undo partial charges when a multi-resource request fails.
reserve :: (ledger: *Resource_Ledger, amounts: .. Ledger_Amount) -> bool {
	pending: [LIMIT_COUNT]s64;
	for amounts {
		if it.amount < 0 || it.amount > S64_MAX - pending[it.name] {
			return false;
		}


		pending[it.name] += it.amount;
	}


	for pending {
		used := ledger.live[it_index] + ledger.reserved[it_index];
		if it > ledger.limits.values[it_index] - used {
			return false;
		}
	}


	for pending {
		ledger.reserved[it_index] += it;
	}

	return true;
}

commit_reserved :: (ledger: *Resource_Ledger, name: Limit_Name, amount: s64) {
	assert(amount >= 0 && amount <= ledger.reserved[name]);
	ledger.reserved[name] -= amount;
	ledger.live[name] += amount;
}

release_reserved :: (ledger: *Resource_Ledger, name: Limit_Name, amount: s64) {
	assert(amount >= 0 && amount <= ledger.reserved[name]);
	ledger.reserved[name] -= amount;
}

release_live :: (ledger: *Resource_Ledger, name: Limit_Name, amount: s64) {
	assert(amount >= 0 && amount <= ledger.live[name]);
	ledger.live[name] -= amount;
}
