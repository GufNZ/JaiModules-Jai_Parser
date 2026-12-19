/*
Disk work can lag behind a session.
The store lane gives pending persistence work a separate order and lifetime so a slow store does not hold the session gate or get to redefine which source revision the provider accepted.

It queues owned intents and coordinates access to the store, including reads, publication, and maintenance.
The platform backend implements filesystem operations; the lane governs when those operations can be performed together.
*/

#if TEST_HOOKS {
	// Identifies store-lane boundaries where tests can pause I/O and check interleavings.
	Store_Lane_Checkpoint :: enum {
		READ_LOCKED;	// A recovery reader holds the store read lock.
		WRITE_WAITING;	// A writer is waiting for exclusive store access.
		COLLECTING;		// The store lane has entered its collection path.
		RECONCILING;	// The store lane is resolving an uncertain publication result.
	}
	test_store_lane_checkpoint: #type (checkpoint: Store_Lane_Checkpoint);
}

#scope_module

// Holds the authority, limits, and pending work for persistence independently of the analysis pipeline.
// Keeping store ordering here means a queued write or concurrent maintenance operation cannot be mistaken for the provider committing a source event under the session gate.
Session_Store :: struct {
	root:				Store_Windows_Root;
	binding:			Store_Record_Binding;
	limits:				Store_Limits;
	writer_epoch:		u64;
	nonce:				u64 = 1;
	initialise:			bool;
	ready:				bool;
	verify_continuity:	type_of(Store_Policy_Registration.verify_continuity);
	continuity_data:	*void;
	sequence:			u64;
	thread:				Thread;
	native_gate:		Mutex;
	readers:			s64;
	started:			bool;
	done:				bool;
	accepting:			bool;
	write_failed:		bool;
	charged_bytes:		u64;
	first:				*Store_Intent_Node;
	last:				*Store_Intent_Node;
}

// Links a publication intent into the lane's pending work while retaining its backing.
Store_Intent_Node :: struct {
	intent:	Store_Intent;
	charge:	u64;
	next:	*Store_Intent_Node;
}

prepare_session_store :: (session: *Session, configuration: Store_Policy_Registration) -> (ok: bool, error: Operation_Error) {
	session.store_mode = .DEGRADED;
	session.store_diagnostic = .UNAVAILABLE;
	allocator := owner_allocator(session);
	allocated, storage := try_output_array(allocator, 1, Session_Store);
	if !allocated {
		return true, {};
	}


	store := storage.data;
	store.* = {};
	session.store = store;
	configured := false;
	defer {
		if !configured {
			destroy_session_store(session);
		}
	}

	version := session.provider.descriptor.document_policy_version;
	policy_status, root_failure, limits := store_admit_windows_policy(
		configuration.policy,
		configuration.project_root,
		version,
		*store.root,
		allocator,
		create_default = configuration.authorise_initialisation
	);
	if policy_status == .UNSUPPORTED && configuration.policy.required_guarantee != .POWER_LOSS_DURABLE {
		return false, capability(STORE_LOCAL_BINDING);
	}


	if policy_status == .INVALID {
		return false, {code = .ADMISSION_DENIED, admission = {kind = .CONFIGURATION_REQUIRED}};
	}


	if policy_status != .READY || root_failure != .NONE {
		return true, {};
	}


	copied, namespace := try_output_bytes(allocator, configuration.policy.store_namespace);
	if !copied {
		return true, {};
	}


	store.binding = {namespace, session.workspace, session.provider.provider_namespace, version};
	store.limits = limits;
	layout, epoch := store_select_windows_writer(*store.root, *store.binding, limits, configuration, allocator);
	if layout == .CONFIGURATION_REQUIRED {
		return false, {code = .ADMISSION_DENIED, admission = {kind = .CONFIGURATION_REQUIRED}};
	}


	if !epoch || (layout != .READY && layout != .INITIALISATION_REQUIRED) {
		return true, {};
	}


	store.writer_epoch = epoch;
	store.initialise = layout == .INITIALISATION_REQUIRED;
	store.ready = layout == .READY;
	store.verify_continuity = configuration.verify_continuity;
	store.continuity_data = configuration.continuity_data;
	configured = true;
	return true, {};
}

start_session_store :: (session: *Session) -> bool {
	store := session.store;
	if !store {
		return true;
	}


	store.thread.data = session;
	if !thread_init(*store.thread, session_store_job, name = "Jai source store") {
		return false;
	}


	init(*store.native_gate);
	lock(
		*session.gate,
		#code {
			store.started = true;
			store.accepting = true;
			session.store_mode = ifx store.initialise then .DEGRADED else .ENABLED;
			session.store_diagnostic = ifx store.initialise then .INITIALISING else .NONE;
		}
	);
	thread_start(*store.thread);
	return true;
}

destroy_session_store :: (session: *Session) {
	store := session.store;
	if !store {
		return;
	}


	if store.started {
		thread_is_done(*store.thread, -1);
		thread_deinit(*store.thread);
		destroy(*store.native_gate);
	}

	closed := store_close_windows_root(*store.root);
	assert(!store.first && !store.charged_bytes && !store.readers && closed);
	free(store.binding.store_namespace.data);
	free(store);
	session.store = null;
}

enqueue_session_store_intent :: (session: *Session, node: *Store_Intent_Node, operation: Operation_ID) -> bool {
	store := session.store;
	if !store || !store.accepting {
		return false;
	}


	if (
		!node || store.sequence == U64_MAX || node.charge > store.limits.transaction_bytes / 2 - store.charged_bytes
		|| node.intent.operation.count != operation.count
	) {
		store.accepting = false;
		session.store_mode = .DEGRADED;
		session.store_diagnostic = ifx node then .PRESSURE else .CAPTURE_FAILED;
		return false;
	}


	store.sequence += 1;
	node.intent.sequence = store.sequence;
	memcpy(node.intent.operation.([]u8).data, operation.([]u8).data, operation.count);
	store.charged_bytes += node.charge;
	if store.last {
		store.last.next = node;
	} else {
		store.first = node;
	}

	store.last = node;
	wake_all(*session.changed);
	return true;
}

make_store_event_changes :: (session: *Session, before: *Provider_Model, batch: Source_Batch) -> (ok: bool, changes: []Store_Slot_Changes) {
	available := session.store.limits.wire;
	available.transaction_bytes /= 2;
	if !store_charge_intent_items(*available, batch.events.count, size_of(Store_Slot_Changes)) {
		return false, [];
	}


	allocated, changes := try_output_array(owner_allocator(session), batch.events.count, Store_Slot_Changes);
	if !allocated {
		return false, [];
	}


	for * batch.events {
		changes[it_index] = store_intent_event_slots(find_document(before, it.document), it);
	}

	return true, changes;
}

make_session_store_intent :: (
	session: *Session,
	model: *Provider_Model,
	batch: Source_Batch,
	changes: []Store_Slot_Changes,
	operation: Operation_ID
) -> *Store_Intent_Node {
	allocation := owner_allocator(session);
	store := session.store;
	limits := store.limits.wire;
	limits.transaction_bytes /= 2;
	if (
		!store_charge_intent_items(*limits, 1, size_of(Store_Intent_Node))
		|| !store_charge_intent_items(*limits, changes.count, size_of(Store_Slot_Changes))
	) {
		return null;
	}


	allocated, nodes := try_output_array(allocation, 1, Store_Intent_Node);
	if !allocated {
		return null;
	}


	ok, intent := capture_store_intent(model, operation, store.writer_epoch, 1, limits, allocation);
	if !ok {
		free(nodes.data,, allocation);
		return null;
	}


	for * intent.documents {
		for event: batch.events {
			if bytes_equal(event.document, it.identity) {
				it.changes = changes[it_index];
				break;
			}
		}
	}

	node := nodes.data;
	charge := size_of(Store_Intent_Node) + intent.documents.count.(u64) * size_of(Store_Intent_Document) + intent.backing.count.(u64);
	node.* = {intent = intent, charge = charge};
	return node;
}

free_session_store_intent :: (node: *Store_Intent_Node) {
	allocator := node.intent.allocator;
	free_store_intent(*node.intent);
	free(node,, allocator);
}

find_windows_recovery_offer :: (
	service: *Service,
	handle: Handle(.SESSION),
	proof: *Store_Continuity_Proof,
	document: []u8
) -> (outcome: Store_Recovery_Outcome, offer: Recovery_Offer) {
	session := use_call(service, handle);
	if !validate_session(session, handle) || !proof || !document.count {
		return .MISS, {};
	}


	store := session.store;
	if !store || !store.ready || !store.verify_continuity || session.lifecycle != .OPEN {
		return .MISS, {};
	}


	if (
		!bytes_equal(proof.workspace, store.binding.workspace)
		|| !bytes_equal(proof.provider_namespace, store.binding.provider_namespace)
		|| proof.document_policy_version != store.binding.document_policy_version
		|| !store_provider_descriptor_equal(proof.provider_descriptor, session.provider.descriptor)
		|| proof.document_bindings.count.(u64) > store.limits.elements
	) {
		return .MISS, {};
	}


	expected: *Document_Binding;
	previous: []u8;
	for * proof.document_bindings {
		if !it.document.count || (previous.count && compare_canonical(previous, it.document) >= 0) {
			return .MISS, {};
		}


		if bytes_equal(it.document, document) {
			expected = it;
		}
		previous = it.document;
	}


	if !expected || expected.provider_policy_version != proof.document_policy_version {
		return .MISS, {};
	}


	verified: bool;
	unlock(*session.gate, #code { verified = store.verify_continuity(proof, store.continuity_data); });
	if !verified || !validate_session(session, handle) || session.lifecycle != .OPEN {
		return .MISS, {};
	}


	current := find_document(session.provider, document);
	if current && (
		current.binding.absolute_path.encoding != expected.absolute_path.encoding
		|| !bytes_equal(current.binding.absolute_path.code_units, expected.absolute_path.code_units)
	) {
		return .MISS, {};
	}


	if store.readers {
		return .BUSY, {};
	}


	store.readers += 1;
	defer {
		store.readers -= 1;
		wake_all(*session.changed);
	}

	allocator := output_allocator();
	unlock(
		*session.gate,
		#code {
			lock(
				*store.native_gate,
				#code {
					#if TEST_HOOKS {
						if test_store_lane_checkpoint {
							test_store_lane_checkpoint(.READ_LOCKED);
						}
					}
					limits := store.limits.wire;
					limits.transaction_bytes -= limits.transaction_bytes / 2;
					if store.binding.store_namespace.count.(u64) > limits.transaction_bytes {
						return .FAULT, {};
					}


					limits.transaction_bytes -= store.binding.store_namespace.count.(u64);
					failure, recovery := store_read_recovery(*store.root, *store.binding, expected, limits, allocator);
					if failure == .NOT_FOUND {
						return .MISS, {};
					}


					if failure != .NONE {
						return .FAULT, {};
					}


					copied, namespace := try_output_bytes(allocator, store.binding.store_namespace);
					if !copied {
						store_free_recovery(*recovery);
						return .FAULT, {};
					}


					return .OFFERED, .{
						candidate_key = recovery.candidate.blob_key,
						store_namespace = namespace,
						document = recovery.candidate.values[2].bytes,
						source_revision = recovery.source.values[1].bytes,
						source_bytes = recovery.source.values[2].bytes,
						context_identity = recovery.source_context.values[1].bytes,
						context_descriptor = recovery.source_context.values[2].bytes,
						provenance = {recovery.candidate.values.count - 14, recovery.candidate.values.data + 13},
						storage = recovery,
						allocator = allocator,
					};
				}
			);
		}
	);


	return .FAULT, {};
}

store_provider_descriptor_equal :: (left: Provider_Adapter_Descriptor, right: Provider_Adapter_Descriptor) -> bool {
	return (
		left.adapter_schema == right.adapter_schema
		&& bytes_equal(left.authority_identity, right.authority_identity)
		&& left.document_policy_version == right.document_policy_version
		&& left.path_platform == right.path_platform
		&& left.case_alias_link_policy.kind == right.case_alias_link_policy.kind
		&& left.case_alias_link_policy.policy_identity == right.case_alias_link_policy.policy_identity
		&& left.reappearance_policy == right.reappearance_policy
		&& left.consistency_capabilities == right.consistency_capabilities
		&& left.lease_capabilities.kind == right.lease_capabilities.kind
		&& left.lease_capabilities.lease_schema == right.lease_capabilities.lease_schema
	);
}

session_store_job :: (thread: *Thread) -> s64 {
	session := thread.data.(*Session);
	store := session.store;
	push_allocator(owner_allocator(session));
	if store.initialise {
		layout := store_prepare_windows_layout(*store.root, *store.binding, store.writer_epoch, store.limits, true);
		lock(
			*session.gate,
			#code {
				store.ready = layout == .READY;
				if layout == .READY && store.accepting {
					session.store_mode = .ENABLED;
					session.store_diagnostic = .NONE;
				} else if layout != .READY {
					store.accepting = false;
					store.write_failed = true;
					session.store_diagnostic = ifx store.root.pending.proposal.count
						then .PUBLICATION_UNCERTAIN
						else .WRITE_FAILED;
				}
				wake_all(*session.changed);
			}
		);
	}

	pending_oversized := false;
	while true {
		node: *Store_Intent_Node;
		locked_stop: bool;
		lock(
			*session.gate,
			#code {
				while !store.first && (session.lifecycle == .OPEN || session.active_admissions || store.readers) {
					wait(*session.changed, *session.gate);
				}

				node = store.first;
				if node {
					store.first = node.next;
					if !store.first {
						store.last = null;
					}
				} else {
					locked_stop = true;
				}
			}
		);

		if locked_stop {
			break;
		}


		outcome := Store_Source_Publication.REJECTED;
		cleanup_incomplete := false;
		if !store.write_failed && store.nonce != U64_MAX {
			store.nonce += 1;
			work_limits := store.limits;
			work_limits.transaction_bytes -= work_limits.transaction_bytes / 2;
			#if TEST_HOOKS {
				if test_store_lane_checkpoint {
					test_store_lane_checkpoint(.WRITE_WAITING);
				}
			}
			lock(
				*store.native_gate,
				#code {
					outcome = store_commit_intent(*store.root, *node.intent, store.nonce, *store.binding, work_limits, true);
					if outcome == .PRESSURE {
						#if TEST_HOOKS {
							if test_store_lane_checkpoint {
								test_store_lane_checkpoint(.COLLECTING);
							}
						}
						collection_limits := work_limits;
						technical_limits: Store_Limits;
						collection_limits.disk_bytes = technical_limits.disk_bytes;
						collection_limits.files = technical_limits.files;
						collected, _ := store_collect_windows(
							*store.root,
							*store.binding,
							collection_limits,
							store.writer_epoch
						);
						cleanup_incomplete = !collected;
						if collected {
							outcome = store_commit_intent(
								*store.root,
								*node.intent,
								store.nonce,
								*store.binding,
								work_limits,
								true,
								allow_oversized = true
							);
						}
					}
				}
			);
		}

		charge := node.charge;
		free_session_store_intent(node);
		lock(
			*session.gate,
			#code {
				store.charged_bytes -= charge;
				if cleanup_incomplete {
					session.store_cleanup_diagnostic = .CLEANUP_INCOMPLETE;
				}
				if outcome == .COMMITTED_OVERSIZED {
					session.store_diagnostic = .OVERSIZED_ADMISSION;
				} else if !store.write_failed && outcome != .COMMITTED && outcome != .ALREADY_COMMITTED {
					pending_oversized = outcome == .UNCERTAIN_OVERSIZED;
					store.accepting = false;
					store.write_failed = true;
					session.store_mode = .DEGRADED;
					session.store_diagnostic = ifx store.root.pending.proposal.count
						then .PUBLICATION_UNCERTAIN
						else ifx outcome == .PRESSURE || outcome == .TECHNICAL_PRESSURE
							then .PRESSURE
							else .WRITE_FAILED;
				}

				wake_all(*session.changed);
			}
		);
	}

	while store.root.pending.proposal.count {
		#if TEST_HOOKS {
			if test_store_lane_checkpoint {
				test_store_lane_checkpoint(.RECONCILING);
			}
		}
		observed := store_reconcile_pending(*store.root, *store.binding, store.limits.wire);
		if pending_oversized && observed == .PROPOSAL {
			lock(*session.gate, #code {
				session.store_diagnostic = .OVERSIZED_ADMISSION;
			});
		}
		if store.root.pending.proposal.count {
			RETRY_INTERVAL_NS :: 250_000_000;
			lock(*session.gate, #code wait_changed(session, RETRY_INTERVAL_NS));
		}
	}

	closed := store_close_windows_root(*store.root);
	lock(
		*session.gate,
		#code {
			store.done = closed;
			check_stopped(session);
			wake_all(*session.changed);
		}
	);

	return 0;
}
