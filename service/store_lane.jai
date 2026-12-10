#scope_module

Session_Store :: struct {
	root:			Store_Windows_Root;
	binding:		Store_Record_Binding;
	limits:			Store_Limits;
	writer_epoch:	u64;
	nonce:			u64 = 1;
	initialise:		bool;
	sequence:		u64;
	thread:			Thread;
	started:		bool;
	done:			bool;
	accepting:		bool;
	write_failed:	bool;
	charged_bytes:	u64;
	first:			*Store_Intent_Node;
	last:			*Store_Intent_Node;
}

Store_Intent_Node :: struct {
	intent:	Store_Intent;
	charge:	u64;
	next:	*Store_Intent_Node;
}

prepare_session_store :: (session: *Session, configuration: Store_Policy_Registration) -> (ok: bool, error: Operation_Error) {
	session.store_mode = .DEGRADED;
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
	policy_status, root_failure, limits := store_admit_windows_policy(configuration.policy, configuration.project_root, version, *store.root, allocator);
	if policy_status == .UNSUPPORTED {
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


	lock(
		*session.gate,
		#code {
			store.started = true;
			store.accepting = true;
			session.store_mode = ifx store.initialise then .DEGRADED else .ENABLED;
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
	}

	closed := store_close_windows_root(*store.root);
	assert(!store.first && !store.charged_bytes && closed);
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

session_store_job :: (thread: *Thread) -> s64 {
	session := thread.data.(*Session);
	store := session.store;
	push_allocator(owner_allocator(session));
	if store.initialise {
		layout := store_prepare_windows_layout(*store.root, *store.binding, store.writer_epoch, store.limits, true);
		lock(
			*session.gate,
			#code {
				if layout == .READY && store.accepting {
					session.store_mode = .ENABLED;
				} else if layout != .READY {
					store.accepting = false;
					store.write_failed = true;
				}
				wake_all(*session.changed);
			}
		);
	}

	while true {
		node: *Store_Intent_Node;
		locked_stop: bool;
		lock(
			*session.gate,
			#code {
				while !store.first && (session.lifecycle == .OPEN || session.active_admissions) {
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
		if !store.write_failed && store.nonce != U64_MAX {
			store.nonce += 1;
			work_limits := store.limits;
			work_limits.transaction_bytes -= work_limits.transaction_bytes / 2;
			outcome = store_commit_intent(*store.root, *node.intent, store.nonce, *store.binding, work_limits, true);
		}

		charge := node.charge;
		free_session_store_intent(node);
		lock(
			*session.gate,
			#code {
				store.charged_bytes -= charge;
				if outcome != .COMMITTED && outcome != .ALREADY_COMMITTED {
					store.accepting = false;
					store.write_failed = true;
					session.store_mode = .DEGRADED;
				}

				wake_all(*session.changed);
			}
		);
	}

	while store.root.pending.proposal.count {
		store_reconcile_pending(*store.root, *store.binding, store.limits.wire);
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
