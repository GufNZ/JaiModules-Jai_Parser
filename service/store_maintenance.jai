#scope_module

Windows_Maintenance_Owner :: struct {
	root:			Store_Windows_Root;
	binding:		Store_Record_Binding;
	limits:			Store_Limits;
	clean_epoch:	u64;
	allocator:		Allocator;
}

free_windows_maintenance_owner :: (owner: *Windows_Maintenance_Owner) {
	closed := store_close_windows_root(*owner.root);
	assert(closed);
	free(owner.binding.store_namespace.data,, owner.allocator);
	free(owner.binding.workspace.data,, owner.allocator);
	free(owner.binding.provider_namespace.data,, owner.allocator);
	free(owner,, owner.allocator);
}

maintain_windows_store :: (
	configuration: Store_Policy_Registration,
	policy_version: u32,
	request: *Store_Maintenance_Request,
	verify: Store_Maintenance_Verifier,
	verification_data: *void,
	allocator: Allocator
) -> Store_Maintenance_Result {
	rejected := Store_Maintenance_Result.{diagnostics = store_diagnostics(.UNAVAILABLE)};
	policy := configuration.policy;
	if (
		!request || !policy.enabled || request.version != STORE_MAINTENANCE_SCHEMA
		|| !bytes_equal(request.store_namespace, policy.store_namespace)
		|| request.quarantine_epochs.count || request.damage_fingerprint.count
		|| request.action > .CLEAR_ALL
	) {
		return rejected;
	}


	allocated, owners := try_output_array(allocator, 1, Windows_Maintenance_Owner);
	if !allocated {
		return rejected;
	}


	owner := owners.data;
	owner.* = {allocator = allocator};
	retained := false;
	defer {
		if !retained {
			free_windows_maintenance_owner(owner);
		}
	}

	status, root_failure, limits := store_admit_windows_policy(policy, configuration.project_root, policy_version, *owner.root, allocator);
	if status != .READY || root_failure != .NONE {
		return rejected;
	}


	owner.limits = limits;
	owner.binding.document_policy_version = policy_version;
	available := limits.wire;
	binding_parts: [3][]u8 = [policy.store_namespace, policy.workspace, policy.provider_namespace];
	for bytes: binding_parts {
		if !store_charge_intent_items(*available, bytes.count, 1) {
			return rejected;
		}


		copied, owned := try_output_bytes(allocator, bytes);
		if !copied {
			return rejected;
		}


		if it_index == 0 {
			owner.binding.store_namespace = owned;
		} else if it_index == 1 {
			owner.binding.workspace = owned;
		} else {
			owner.binding.provider_namespace = owned;
		}
	}


	head_failure, head := store_read_owned_head(*owner.root, *owner.binding, available, allocator);
	if head_failure != .NONE {
		return rejected;
	}


	defer store_free_windows_head(*head, allocator);

	if !store_reserve_decoded_bytes(*available, *head.record, head.bytes.count.(u64)) {
		return rejected;
	}


	manifest_failure, manifest := store_read_manifest_for_head(*owner.root, head.record.values, *owner.binding, available, allocator);
	if manifest_failure != .NONE {
		return rejected;
	}


	defer free_store_wire_decoded(*manifest);

	if (
		!store_reserve_decoded_bytes(*available, *manifest)
		|| store_check_manifest_graph(*owner.root, manifest.values, *owner.binding, available, allocator) != .NONE
	) {
		return rejected;
	}


	if request.action == .INSPECT {
		copied, commit := try_output_bytes(allocator, manifest.values[7].bytes);
		return ifx copied
			then Store_Maintenance_Result.{state = .NO_CHANGE, commit = commit, cleanup_complete = true, allocator = allocator}
			else rejected;
	}


	if (
		!request.expected_commit.count || !bytes_equal(request.expected_commit, manifest.values[7].bytes)
		|| !request.host_confirmation.count || request.host_confirmation.count.(u64) > limits.value_bytes
		|| !verify || !configuration.reserve_writer_epoch || !verify(request, verification_data)
	) {
		return rejected;
	}


	floor := manifest.values[9].number;
	epoch := configuration.reserve_writer_epoch(floor, configuration.epoch_data);
	if epoch <= floor {
		return rejected;
	}


	owner.clean_epoch = epoch;

	mergable, merge := store_plan_clear(owner, request, manifest.values, epoch, *available, allocator);
	if !mergable {
		return rejected;
	}


	defer store_free_intent_merge(*merge);

	encoded, proposal := encode_store_successor(epoch, 0, manifest.values[11], manifest.values, head.record.values[3].number, 1, merge.references, true, *owner.binding, available, allocator);
	if !encoded {
		return rejected;
	}


	defer free_store_intent_successor(*proposal);

	measured, usage := store_measure_usage(*owner.root, limits);
	if !measured || !store_reserve_intent_disk(*usage, limits, *merge, *proposal) {
		return {diagnostics = store_diagnostics(.PRESSURE)};
	}


	epoch_bytes := epoch_bytes_le(epoch);
	nonce := epoch_bytes_le(1);
	commit_ok, commit := try_output_key(allocator, "store-commit", owner.binding.store_namespace, epoch_bytes, nonce);
	if !commit_ok {
		return rejected;
	}


	installation := Store_Intent.{writer_epoch = epoch};
	installed := store_install_intent_artifacts(*owner.root, *installation, *merge);
	if !installed {
		free(commit.data,, allocator);
		return {diagnostics = store_diagnostics(.WRITE_FAILED)};
	}


	store_free_intent_merge(*merge);
	free_store_wire_decoded(*manifest);
	key := digest_128(xx proposal.manifest);
	publication := store_install_prepared_head(*owner.root, *head, proposal.head, proposal.manifest, key, *owner.binding, limits.wire, epoch, 0, allocator);
	if publication == .UNCERTAIN {
		retained = true;
		return {state = .PARTIAL, commit = commit, diagnostics = store_diagnostics(.PUBLICATION_UNCERTAIN), pending_owner = owner, allocator = allocator};
	}


	if publication != .COMMITTED {
		free(commit.data,, allocator);
		return {diagnostics = store_diagnostics(.WRITE_FAILED)};
	}


	free_store_intent_successor(*proposal);
	store_free_windows_head(*head, allocator);
	return finish_windows_maintenance(owner, commit);
}

store_plan_clear :: (
	owner: *Windows_Maintenance_Owner,
	request: *Store_Maintenance_Request,
	manifest: []Store_Wire_Value,
	epoch: u64,
	available: *Store_Wire_Limits,
	allocator: Allocator
) -> (ok: bool, merge: Store_Intent_Merge) {
	if request.action == .CLEAR_ALL {
		return true, {};
	}


	count := manifest[12].number.(s64);
	if !store_charge_intent_items(available, count, size_of(Store_Intent_Document_Ref)) {
		return false, {};
	}


	refs_ok, refs := try_output_array(allocator, count, Store_Intent_Document_Ref);
	if !refs_ok {
		return false, {};
	}


	merge := Store_Intent_Merge.{references = refs, allocator = allocator};
	complete := false;
	defer {
		if !complete {
			store_free_intent_merge(*merge);
		}
	}

	if request.action == .CLEAR_RECOVERY {
		if !store_charge_intent_items(available, count, size_of(Store_Intent_Artifacts)) {
			return false, {};
		}


		edits_ok, edits := try_output_array(allocator, count, Store_Intent_Artifacts);
		if !edits_ok {
			return false, {};
		}


		for * edits it.* = {};
		merge.edits = edits;
	}

	for * refs {
		cursor := 13 + 5 * it_index;
		it.* = {store_reference_key(manifest, cursor), manifest[cursor + 4].number};
		if request.action != .CLEAR_RECOVERY {
			continue;
		}


		failure, document := store_read_reference(*owner.root, manifest, cursor, .DOCUMENT, *owner.binding, available.*, allocator);
		if failure != .NONE {
			return false, {};
		}


		defer free_store_wire_decoded(*document);

		working := available.*;
		if !store_reserve_decoded_bytes(*working, *document) {
			return false, {};
		}


		encoded, artifact := store_encode_clear_recovery(document.values, *owner.binding, epoch, request.host_confirmation, working, allocator);
		if !encoded {
			return false, {};
		}


		edit := *merge.edits[it_index];
		edit.allocator = allocator;
		edit.items[0] = artifact;
		edit.count = 1;
		if !store_charge_intent_items(available, artifact.text.count, 1) {
			return false, {};
		}


		merge.bytes += artifact.text.count.(u64);
		it.* = {artifact.key, artifact.text.count.(u64)};
	}

	complete = true;
	return true, merge;
}

store_encode_clear_recovery :: (
	document: []Store_Wire_Value,
	binding: *Store_Record_Binding,
	epoch: u64,
	confirmation: []u8,
	limits: Store_Wire_Limits,
	allocator: Allocator
) -> (ok: bool, artifact: Store_Intent_Artifact) {
	cursor := 7;
	if !stored_stamp_matches(document, *cursor) {
		return false, {};
	}


	state := document[cursor].number;
	cursor += 1;
	if state {
		cursor += ifx state == 2 then 10 else 5;
		if !stored_observation_matches(document, *cursor, binding) {
			return false, {};
		}
	}


	storage: [64]Store_Wire_Value;
	values: []Store_Wire_Value = {0, storage.data};
	append_store_intent_fields(*values, .{cursor, document.data});
	append_store_intent_fields(
		*values,
		Store_Wire_Value.[
			{type = .VARIANT},
			{type = .RECORD},
			{type = .UNSIGNED, number = epoch},
			{type = .UNSIGNED},
			{type = .VARIANT, number = 2},
			{type = .ENUM, number = 1},
			{type = .BYTES, bytes = confirmation},
		]
	);
	ok, text, key := encode_store_record(.DOCUMENT, values, limits, allocator, binding);
	return ok, Store_Intent_Artifact.{.DOCUMENT, text, key};
}

finish_windows_maintenance :: (owner: *Windows_Maintenance_Owner, commit: []u8) -> Store_Maintenance_Result {
	complete := store_collect_windows(*owner.root, *owner.binding, owner.limits, owner.clean_epoch, owner.allocator);
	return {
		state = ifx complete then .COMMITTED else .PARTIAL,
		commit = commit,
		cleanup_complete = complete,
		diagnostics = store_diagnostics(ifx complete then .NONE else .CLEANUP_INCOMPLETE),
		allocator = owner.allocator,
	};
}

reconcile_windows_maintenance :: (result: *Store_Maintenance_Result) -> bool {
	owner := result.pending_owner.(*Windows_Maintenance_Owner);
	if !owner {
		return true;
	}


	seen := store_reconcile_pending(*owner.root, *owner.binding, owner.limits.wire, owner.allocator);
	if seen == .PROPOSAL {
		result.* = finish_windows_maintenance(owner, result.commit);
	} else if seen == .PREDECESSOR {
		allocator := result.allocator;
		free(result.commit.data,, allocator);
		result.* = {diagnostics = store_diagnostics(.WRITE_FAILED)};
	} else {
		return false;
	}


	free_windows_maintenance_owner(owner);
	return true;
}
