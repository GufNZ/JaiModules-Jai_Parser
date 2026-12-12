/*
A published parse must outlive the input buffer and unrelated parses.
It also cannot depend on a later resolution pass mutating the tree while readers hold it.

The service groups source, filename, tree, and backing into an owned syntax snapshot and parses without identifier resolution.
Projections and indices can borrow from that owner, and the coordinator can retain it independently of the provider's current source selection.
*/

// Owned syntax snapshot (CACHE_MIGRATION_PLAN.md phase 3 step 1): one owner for source bytes, filename and every parse allocation.
// Parsed with `resolve_identifiers = false` (E6), so nothing writes into the published tree after parsing.

SYNTAX_SNAPSHOT_SCHEMA :: "jai-cache-syntax-snapshot/1";

// Owns the bytes and parser backing as a unit because the tree and some token text borrow storage.
// Retaining this unit lets readers outlive the source submission without relying on another parse's pools, while leaving projection and indexing free to borrow the same bytes.
Owned_Syntax :: struct {
	backing: *Syntax_Backing;
	#if TEST_HOOKS {
		member_references: s64;
	}
	source: string;
	filename: string;
	parsed: Parser.Parsed_Source;

	// Retains ambient parser allocations and identifies the producing allocator.
	storage: Pool;
}

// The `jai-cache-syntax-snapshot/1` envelope: one exact capture, or no envelope at all if any part fails conversion:
// Couples the owner with projected observations so local IDs, spans, and borrowed text agree.
// A recoverable parse can still supply useful evidence; a missing root is represented explicitly rather than turning a failure or partial result into a fabricated empty source file.
Syntax_Snapshot :: struct {
	allocator:			Allocator;
	owner:				*Owned_Syntax;
	source:				string;

	// -1 only for a safely retained parse with no root, never a fabricated empty file:
	root:				s64;
	nodes:				[]Node_Record;
	helpers:			[]Helper_Record;
	tokens:				[]Token_Record;
	synthetic_tokens:	[]Synthetic_Token_Record;
	recoveries:			[]Recovery_Observation;
	diagnostics:		[]Raw_Diagnostic;
	parse_status:		Parse_Status_Observation;
	token_projection:	*Token_Projection;
	node_projection:	*Node_Projection;
}

// Centralizes the allocations that must outlive a published syntax snapshot.
Syntax_Backing :: struct {
	previous:	*Syntax_Backing;
	next:		*Syntax_Backing;
}

// Copies `source` and `filename` first, so the caller's buffers can be released or overwritten immediately afterwards:
own_parse :: (source: string, filename: string) -> *Owned_Syntax {
	owned := try_own_parse(source, filename);
	assert(owned != null);
	return owned;
}

try_own_parse :: (source: string, filename: string) -> *Owned_Syntax {
	allocator := context.allocator;
	ok, owners := try_output_array(allocator, 1, Owned_Syntax);
	if !ok {
		return null;
	}


	owned := owners.data;
	owned.* = {};
	source_ok, source_copy := try_output_bytes(allocator, xx source);
	if !source_ok {
		free(owned);
		return null;
	}


	filename_ok, filename_copy := try_output_bytes(allocator, xx filename);
	if !filename_ok {
		free(source_copy.data);
		free(owned);
		return null;
	}


	owned.source = xx source_copy;
	owned.filename = xx filename_copy;
	set_allocators(*owned.storage, allocator);

	node_pool: Pool;
	set_allocators(*node_pool, allocator);
	if !try_prepare_pool_block(*node_pool) {
		release_owned_syntax(owned);
		return null;
	}


	checked_allocator := Allocator.{proc = syntax_backing_allocate, data = owned};
	ok_parse: bool;
	{
		push_allocator(pool_allocator_proc, *owned.storage);
		ok_parse, owned.parsed = Parser.parse_file_with_prepared_node_pool(
			owned.source,
			owned.filename,
			*node_pool,
			checked_allocator,
			resolve_identifiers = false
		);
	}

	if !ok_parse {
		release(*node_pool);
		release_owned_syntax(owned);
		return null;
	}


	return owned;
}

release_owned_syntax :: (owned: *Owned_Syntax) {
	push_allocator(owned.storage.block_allocator);
	Parser.release_parser_tree(*owned.parsed);
	Parser.release_parser_names(*owned.parsed);
	while owned.backing {
		header := owned.backing;
		owned.backing = header.next;
		free(header);
	}
	release(*owned.storage);
	free(owned.filename.data);
	free(owned.source.data);
	free(owned);
}

syntax_backing_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, memory: *void, data: *void) -> *void {
	owned := data.(*Owned_Syntax);
	allocator := owned.storage.block_allocator;
	result: *Syntax_Backing;
	if mode == .ALLOCATE || mode == .RESIZE {
		if size <= 0 || size > S64_MAX - size_of(Syntax_Backing) {
			return null;
		}


		result = allocator.proc(.ALLOCATE, size + size_of(Syntax_Backing), 0, null, allocator.data).(*Syntax_Backing);
		if !result {
			return null;
		}


		result.* = {next = owned.backing};
		if owned.backing {
			owned.backing.previous = result;
		}

		owned.backing = result;
		if mode == .RESIZE && old_size {
			memcpy(result + 1, memory, min(size, old_size));
		}
	}


	if memory && (mode == .FREE || mode == .RESIZE) {
		old := memory.(*Syntax_Backing) - 1;
		if old.previous {
			old.previous.next = old.next;
		} else {
			owned.backing = old.next;
		}

		if old.next {
			old.next.previous = old.previous;
		}

		free(old,, allocator);
	}

	return ifx result then result + 1 else null;
}

// Assemble a snapshot only once both projections succeed.
// Recovery owners can be named only after the node walk establishes which parser nodes are published and assigns their IDs.
project_snapshot :: (owner: *Owned_Syntax) -> Projection_Fault, *Syntax_Snapshot {
	token_fault, tokens := project_tokens(owner);
	if token_fault.failure != .NONE {
		return token_fault, null;
	}


	node_fault, nodes := project_nodes(owner);
	if node_fault.failure != .NONE {
		release_token_projection(tokens);
		return node_fault, null;
	}


	for * tokens.recoveries {
		if it.owner == .UNPUBLISHED {
			found, id := table_find(*nodes.node_ids, owner.parsed.recovery_records[it_index].owner);
			if found {
				it.owner = .NODE;
				it.owner_node_id = id;
			}
		}
	}


	ok, snapshots := try_output_array(context.allocator, 1, Syntax_Snapshot);
	if !ok {
		release_node_projection(nodes);
		release_token_projection(tokens);
		return {failure = .RESOURCE_LIMIT, record = "snapshot"}, null;
	}


	snapshot := snapshots.data;
	snapshot.* = {
		allocator			= context.allocator,
		owner				= owner,
		source				= owner.source,
		root				= nodes.root,
		nodes				= nodes.nodes,
		helpers				= nodes.helpers,
		tokens				= tokens.tokens,
		synthetic_tokens	= tokens.synthetic_tokens,
		recoveries			= tokens.recoveries,
		diagnostics			= tokens.diagnostics,
		parse_status		= tokens.parse_status,
		token_projection	= tokens,
		node_projection		= nodes
	};

	return {}, snapshot;
}

release_snapshot :: (snapshot: *Syntax_Snapshot) {
	push_allocator(snapshot.allocator);
	release_node_projection(snapshot.node_projection);
	release_token_projection(snapshot.token_projection);
	free(snapshot);
}
