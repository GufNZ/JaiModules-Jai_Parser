/*
Clients need declaration locations and names without learning every parser node layout.
A syntax index can answer those questions while leaving binding and semantic resolution to a different layer.

The adapter walks authored preorder and treats a compound declaration as one binding group.
It records where coverage is incomplete rather than silently guessing, and borrows spelling bytes from the snapshot it indexes.
*/

// Declaration index adapter (phase 3 step 4): `jai-cache-syntax-declaration-index/1` over one `Syntax_Snapshot`, per CACHE_CONTRACTS.md and the registry's declaration-index sections.
// Snapshot node IDs are authored preorder, so walking them in order yields the declaration-event order; a compound emits its whole binding group when it is reached.
// The index borrows bytes from its snapshot and must be released first.

DECLARATION_INDEX_SCHEMA	:: "jai-cache-syntax-declaration-index/1";
AUTHORED_EDGES_SCHEMA		:: "jai-cache-authored-edges/1";
SYNTAX_ADAPTER_SCHEMA		:: "jai-cache-syntax-adapter/1";
SYNTAX_REGISTRY_BINDING		:: "jai-parser-syntax-registry/1";

// Names syntax the adapter handles so index coverage can be described against its supported features.
Adapter_Feature :: struct {
	name:				string;
	method:				string;
	observation_schema:	string;
}

// Identifies the portion of the index to which a coverage qualification applies.
Coverage_Subject :: struct {
	// Selects the scope to which the coverage qualification applies.
	kind: enum u8 {
		DOCUMENT;	// The qualification applies to the whole document.
		NODE;		// The qualification applies to a particular snapshot node.
	};
	local_node_id: u64;
}

// Explains why an index observation is incomplete or cannot be treated as authoritative.
Coverage_Reason :: struct {
	code:			Coverage_Code;
	subject:		Coverage_Subject;
	field_path:		[]Path_Step;
	impacts:		Coverage_Impact;

	// Null when no origin is available:
	origin:			*Origin;

	detail_utf8:	string;
}

// Carries the spelling evidence used to name an index entry.
Entry_Name :: struct {
	using payload: union kind: enum u8 {
		SPELLED;	// Source spelling was correlated with the producer name.
		ANONYMOUS;	// The syntax does not declare a name.
		MISSING;	// A name was expected but absent from the source.
		UNMAPPED;	// The producer name cannot be reliably mapped to source spelling.
	} {
		.SPELLED,, spelled: struct {
			origin:					Origin;
			spelling_bytes:			[]u8;
			producer_name_bytes:	[]u8;
			// Preserves the producer's name form without inferring it from the bytes.
			form: enum u8 {
				IDENTIFIER;	// The spelling is an identifier.
				OPERATOR;	// The spelling denotes an operator.
			};
			recovery_origins:		[]Origin;
		};

		.MISSING,, missing_origin:	Origin;

		.UNMAPPED,, unmapped: struct {
			producer_name_bytes:	[]u8;
			reason:					Coverage_Reason;
		};
	};
}

// Identifies the enclosing syntax container without requiring a consumer to walk parser pointers.
Container :: struct {
	// Distinguishes root membership from containment inside another syntax node.
	kind: enum u8 {
		ROOT;			// The entry is contained by the document root.
		DECLARATION;	// The entry is contained by another declaration entry.
		SHARED_REGION;	// The entry is contained by a region shared by multiple bindings.
	};

	// Entry ID for `.DECLARATION`, region ID for `.SHARED_REGION`:
	local_id: u64;
}

// Snapshot node IDs; -1 means not set:
// Records the syntax that justifies an index entry's scope classification.
Scope_Basis :: struct {
	statement_list_node_id			:= -1;
	preceding_directive_node_id	:= -1;
}

// Preserves the visibility directives observed in source without claiming resolved visibility.
Visibility_Syntax :: struct {
	scope_directive:	Scope_Directive_Tag;
	scope_basis:		Scope_Basis;
	observations:		[]Origin;
}

// Represents the name evidence for a program export separately from its declaration spelling.
Program_Export_Name :: struct {
	origin:			Origin;
	value_bytes:	[]u8;
}

// Records a particular use of program export syntax and where it occurred.
Program_Export_Occurrence :: struct {
	marker_origin: Origin;

	// Null when no string token follows the marker:
	name_argument: *Program_Export_Name;
}

// Qualifies index evidence originating in a parse that needed recovery.
Recovery_Status :: struct {
	using payload: union kind: enum u8 {
		PARSED;			// The entry is supported by ordinary parse evidence.
		RECOVERED;		// Recovery evidence affected the entry.
		UNCLASSIFIED;	// The supplied reason explains why recovery status could not be established.
	} {
		.UNCLASSIFIED,, reason: Coverage_Reason;
	};
}

// Publishes a declaration and its syntax evidence for callers that need to find names without semantic analysis.
Index_Entry :: struct {
	local_entry_id:			u64;
	declaration_node_id:	u64;
	name:					Entry_Name;
	// Records the syntax that produced the entry without implying a semantic declaration kind.
	syntax_kind: enum u8 {
		DECLARATION;		// An ordinary declaration recognised by the syntax adapter.
		COMPOUND_BINDING;	// One declared binding of a compound declaration.
		ENUM_MEMBER;		// A declared member of an enum.
	};
	declaration_origin:		Origin;
	container:				Container;
	visibility_syntax:		Visibility_Syntax;

	// Null when the declaration has no `#program_export` prefix.  Every binding of one compound shares one occurrence:
	program_export_syntax:	*Program_Export_Occurrence;

	recovery_status:		Recovery_Status;
}

// Identifies source coverage shared by entries so common syntax need not be attributed to just one declaration.
Shared_Region :: struct {
	local_region\_id:	u64;
	compound_node_id:	u64;
	parent_container:	Container;
	binding_entries:	[]u64;
}

// Summarizes the limitations a consumer must consider before relying on index entries.
Index_Coverage :: struct {
	// Separates complete traversal from a partial result that carries qualifications.
	kind: enum u8 {
		COMPLETE_SYNTAX_TRAVERSAL;	// Traversal found no coverage limitation for the registered syntax.
		PARTIAL_SYNTAX_TRAVERSAL;	// One or more reasons qualify what the traversal could establish.
	};
	reasons: []Coverage_Reason;
}

// Bundles declaration entries with shared regions and coverage evidence for one syntax result.
Declaration_Index :: struct {
	snapshot:		*Syntax_Snapshot;
	coverage:		Index_Coverage;
	entries:		[]Index_Entry;
	shared_regions:	[]Shared_Region;
	storage:		Pool;
}

// The five capability features in the registry's table order:
SYNTAX_ADAPTER_FEATURES :: Adapter_Feature.[
	{"authored_edges",			"CAPTURED",			AUTHORED_EDGES_SCHEMA},
	{"builder_function_routes",	"RECONSTRUCTED",	"jai-parser-route-correlation/1"},
	{"compound_routes",			"CAPTURED",			"jai-parser-compound-tokens/1"},
	{"name_origins",			"RECONSTRUCTED",	"jai-parser-name-correlation/1"},
	{"metadata_origins",		"RECONSTRUCTED",	"jai-parser-metadata-correlation/1"}
];

// Gives coverage limitations stable reason codes that do not depend on diagnostic wording.
Coverage_Code :: enum u8 {
	UNAVAILABLE_OBSERVATION;	// A required syntax observation was not available.
	UNMAPPED_NODE_KIND;			// The adapter cannot interpret the projected node kind.
	UNMAPPED_FIELD;				// The adapter cannot interpret a projected field.
	UNCLASSIFIED_ROUTE;			// The adapter cannot classify a path through the syntax.
	UNMAPPED_ORIGIN;			// The observation cannot be attributed to an exact source origin.
	UNMAPPED_NAME;				// A name cannot be correlated with trustworthy source spelling.
	UNCORRELATED_METADATA;		// Metadata cannot be associated with the expected syntax evidence.
	UNKNOWN_VISIBILITY;			// The governing visibility syntax could not be established.
	UNPROVEN_CHILD_ORDER;		// Available evidence does not establish child traversal order.
	OPAQUE_SYNTAX;				// The syntax adapter deliberately does not traverse this form.
	UNREGISTERED_SHARING;		// The observed sharing has no registered interpretation.
}

// A set whose bit order is the registry's impact order, so its members are nonduplicated and ordered by construction:
// Marks which index guarantees a coverage limitation affects.
Coverage_Impact :: enum_flags u8 {
	DECLARATION_SET;	// Which declarations are present may be incomplete.
	CONTAINMENT;		// Which syntax encloses an entry may be uncertain.
	NAMES;				// Name classification or spelling may be incomplete.
	SOURCE_MAPPING;		// Mapping back to original source may be incomplete.
	VISIBILITY;			// The scope or visibility basis may be unknown.
	ORDER;				// Relative order may not be established.
	METADATA;			// Attribution of declaration metadata may be incomplete.
	RECOVERY;			// The effect of parser recovery may not be established.
}

// Classifies source directives that change the scope or visibility basis of later entries.
Scope_Directive_Tag :: enum u8 {
	UNSPECIFIED;		// No applicable explicit scope directive was observed.
	SCOPE_EXPORT;		// The applicable syntax is #scope_export.
	SCOPE_MODULE;		// The applicable syntax is #scope_module.
	SCOPE_FILE;			// The applicable syntax is #scope_file.
	RECOVERED_UNKNOWN;	// Recovery prevents classifying the applicable directive.
}

// `K("syntax-adapter", [schema_id, registry_binding, K(feature_name, [method_tag, observation_schema])...])`:
syntax_adapter_descriptor :: () -> []u8 {
	fields: [SYNTAX_ADAPTER_FEATURES.count + 2][]u8;
	fields[0] = xx SYNTAX_ADAPTER_SCHEMA;
	fields[1] = xx SYNTAX_REGISTRY_BINDING;
	for SYNTAX_ADAPTER_FEATURES {
		fields[it_index + 2] = make_key(it.name, xx it.method, xx it.observation_schema);
	}

	return make_key("syntax-adapter", ..fields);
}

operator == :: (a: Container, b: Container) -> bool {
	return a.kind == b.kind && a.local_id == b.local_id;
}

project_declaration_index :: (snapshot: *Syntax_Snapshot) -> Projection_Fault, *Declaration_Index {
	fault, index := project_declaration_index_impl(snapshot);
	return fault, index;
}

#if TEST_HOOKS {
	project_declaration_index_small_pool_for_test :: (snapshot: *Syntax_Snapshot) -> Projection_Fault, *Declaration_Index {
		fault, index := project_declaration_index_impl(snapshot, small_pool = true);
		return fault, index;
	}
}

release_declaration_index :: (index: *Declaration_Index) {
	push_allocator(index.storage.block_allocator);
	free_index_lists(index.entries, index.shared_regions, index.coverage.reasons, context.allocator);
	release(*index.storage);
	free(index);
}

#scope_file

// Accumulates entries and coverage while walking the syntax used to build the declaration index.
Index_Builder :: struct {
	snapshot: *Syntax_Snapshot;
	storage: *Pool;

	// Owning node, top-level owning field and that field's list position (-1 when not a list element), per node ID:
	parents:		[]s64;
	edges:			[]string;
	edge_elements:	[]s64;

	// Container of the node itself, and the container its owned children inherit:
	outer:		[]Container;
	inner:		[]Container;
	region_ids:	[]s64;

	// Nearest owning statement list and the position of the statement containing the node, or -1:
	anchor_lists:		[]s64;
	anchor_positions:	[]s64;
	enum_mode:			[]bool;

	// Per statement list: the last direct scope directive reached so far in preorder:
	last_directive:	[]s64;

	// Entry of an ordinary declaration or bare enum member node, or -1:
	entry_of_node:	[]s64;
	entries:		[..]Index_Entry;
	regions:		[..]Shared_Region;
	reasons:		[..]Coverage_Reason;
	fault:			Projection_Fault;
}

// Carries a shared path prefix while descending indexable syntax edges.
Index_Edge_Prefix :: struct {
	steps:	[2]Path_Step;
	count:	s64;
}

// Pairs spellings encountered together while extracting declaration names.
Name_Pair :: struct {
	key:	string;
	token:	string;
}

// Multi-character operator-declaration names from `parse_operator_declaration_name`, with the token each consumes:
NAMED_OPERATOR_SPELLINGS :: Name_Pair.[
	{"==",		"ISEQUAL"},
	{"!=",		"ISNOTEQUAL"},
	{"<=",		"LESSEQUALS"},
	{">=",		"GREATEREQUALS"},
	{"&&",		"LOGICAL_AND"},
	{"||",		"LOGICAL_OR"},
	{"<<",		"SHIFT_LEFT"},
	{">>",		"SHIFT_RIGHT"},
	{"<<<",	"ROTATE_LEFT"},
	{">>>",	"ROTATE_RIGHT"},
	{"+=",		"PLUSEQUALS"},
	{"-=",		"MINUSEQUALS"},
	{"*=",		"TIMESEQUALS"},
	{"/=",		"DIVEQUALS"},
	{"%=",		"MODEQUALS"},
	{"<<=",	"SHIFT_LEFT_EQUALS"},
	{">>=",	"SHIFT_RIGHT_EQUALS"},
	{"<<<=",	"ROTATE_LEFT_EQUALS"},
	{">>>=",	"ROTATE_RIGHT_EQUALS"},
	{"&=",		"BITWISE_AND_EQUALS"},
	{"|=",		"BITWISE_OR_EQUALS"},
	{"^=",		"BITWISE_XOR_EQUALS"},
	{"&&=",	"LOGICAL_AND_EQUALS"},
	{"||=",	"LOGICAL_OR_EQUALS"}
];

SINGLE_CHARACTER_OPERATORS :: "+-*/%<>=.!~&|^";

// Compound assignment operators (`operator_type` names) and the shared operator token each records:
ASSIGNMENT_OPERATOR_TOKENS :: Name_Pair.[
	{"PLUS_ASSIGN",			"PLUSEQUALS"},
	{"MINUS_ASSIGN",			"MINUSEQUALS"},
	{"TIMES_ASSIGN",			"TIMESEQUALS"},
	{"DIV_ASSIGN",				"DIVEQUALS"},
	{"MOD_ASSIGN",				"MODEQUALS"},
	{"SHIFT_LEFT_ASSIGN",		"SHIFT_LEFT_EQUALS"},
	{"SHIFT_RIGHT_ASSIGN",		"SHIFT_RIGHT_EQUALS"},
	{"ROTATE_LEFT_ASSIGN",		"ROTATE_LEFT_EQUALS"},
	{"ROTATE_RIGHT_ASSIGN",	"ROTATE_RIGHT_EQUALS"},
	{"BITWISE_AND_ASSIGN",		"BITWISE_AND_EQUALS"},
	{"BITWISE_OR_ASSIGN",		"BITWISE_OR_EQUALS"},
	{"BITWISE_XOR_ASSIGN",		"BITWISE_XOR_EQUALS"},
	{"LOGICAL_AND_ASSIGN",		"LOGICAL_AND_EQUALS"},
	{"LOGICAL_OR_ASSIGN",		"LOGICAL_OR_EQUALS"}
];

RECOVERY_ATTRIBUTION_DETAIL	:: "A recovery event's recorded owner is not part of the published syntax, so it cannot be attributed to declarations.";
AMBIGUOUS_RECOVERY_DETAIL	:: "A recovery event at this declaration's first token may have been recorded before or after its builder began.";

free_index_lists :: (entries: []Index_Entry, regions: []Shared_Region, reasons: []Coverage_Reason, allocator: Allocator) {
	for regions {
		if it.binding_entries.data {
			free(it.binding_entries.data,, allocator);
		}
	}

	for (*void).[entries.data, regions.data, reasons.data] {
		if it {
			free(it,, allocator);
		}
	}
}

project_declaration_index_impl :: (snapshot: *Syntax_Snapshot, $small_pool := false) -> Projection_Fault, *Declaration_Index {
	ok, indices := try_output_array(context.allocator, 1, Declaration_Index);
	if !ok {
		return {failure = .RESOURCE_LIMIT, record = "declaration_index"}, null;
	}


	index := indices.data;
	index.* = {};
	index.snapshot = snapshot;
	#if small_pool {
		export_size := max(size_of(Program_Export_Occurrence), size_of(Program_Export_Name));
		index.storage.memblock_size = HEADER_SIZE + export_size + 8;
		index.storage.oversized_size = export_size + 1;
	}

	set_allocators(*index.storage, context.allocator);

	fault := fill_declaration_index(index);
	if fault.failure != .NONE {
		release_declaration_index(index);
		return fault, null;
	}


	return fault, index;
}

// Establish owning edges before emitting entries.  Containment, scope, and recovery attribution
// all depend on the same owner chain; following aliases as owners could duplicate declarations.
fill_declaration_index :: (index: *Declaration_Index) -> Projection_Fault {
	b := Index_Builder.{snapshot = index.snapshot, storage = *index.storage};
	transferred := false;
	defer {
		if !transferred {
			free_index_lists(b.entries, b.regions, b.reasons, b.storage.block_allocator);
		}
	}

	nodes := b.snapshot.nodes;
	count := nodes.count;
	layout: Description_Storage;
	if !layout_index_scratch(*b, *layout, count) {
		return {failure = .RESOURCE_LIMIT, record = "declaration_index_scratch"};
	}


	allocator := context.allocator;
	ok, scratch := try_output_array(allocator, layout.used, u8);
	if !ok {
		return {failure = .RESOURCE_LIMIT, record = "declaration_index_scratch"};
	}


	defer free(scratch.data,, allocator);

	layout = {bytes = scratch};
	assert(layout_index_scratch(*b, *layout, count));
	for 0..count - 1 {
		b.parents[it] = -1;
		b.last_directive[it] = -1;
		b.entry_of_node[it] = -1;
	}

	push_allocator(pool_allocator_proc, *index.storage);

	// Entry emission relies on a single owner per node and must wait until those links are checked.
	// First pass: resolve owning edges into tables keyed by snapshot node ID:
	for record, id: nodes {
		for record.fields {
			link(*b, it.value, id, index_edge_prefix({}, it.path));
		}

		if b.fault.failure != .NONE {
			return b.fault;
		}
	}


	// Emit an entire compound's binding group here so its entries precede any declarations in its shared payload.
	// Second pass: inherit container and scope state in preorder:
	for record, id: nodes {
		parent := b.parents[id];
		edge := b.edges[id];
		parent_kind: string;
		if id == 0 {
			b.anchor_lists[id] = -1;
			b.anchor_positions[id] = -1;
		} else {
			if parent < 0 {
				return {.INVALID_REFERENCE, "nodes", id};
			}


			parent_kind = nodes[parent].kind;
			b.outer[id] = ifx parent_kind == "COMPOUND_DECLARATION" && edge != "comma_separated_assignment"
				then Container.{kind = .SHARED_REGION, local_id = xx b.region_ids[parent]}
				else b.inner[parent];

			if parent_kind == "BLOCK" && edge == "statements" {
				b.anchor_lists[id] = parent;
				b.anchor_positions[id] = b.edge_elements[id];
			} else {
				b.anchor_lists[id] = b.anchor_lists[parent];
				b.anchor_positions[id] = b.anchor_positions[parent];
			}
		}

		b.inner[id] = b.outer[id];
		direct_statement := parent_kind == "BLOCK" && edge == "statements";
		if record.kind == {
			case "DECLARATION";
				// A compound's shared properties are a helper declaration, not an entry:
				if parent_kind != "COMPOUND_DECLARATION" || edge != "declaration_properties" {
					entry := emit_declaration(*b, id);
					if b.fault.failure != .NONE {
						return b.fault;
					}


					b.inner[id] = {kind = .DECLARATION, local_id = entry};
					b.entry_of_node[id] = xx entry;
				}

			case "COMPOUND_DECLARATION";
				emit_compound(*b, id);

			case "IDENT";
				if direct_statement && b.enum_mode[parent] {
					emit_enum_member(*b, id);
				}

			case "BLOCK";
				b.enum_mode[id] = is_enum_member_block(*b, id);

			case "DIRECTIVE_SCOPE";
				if direct_statement {
					b.last_directive[parent] = id;
				}
		}

		if b.fault.failure != .NONE {
			return b.fault;
		}
	}


	// Nodes without their own entry can still carry evidence that affects an owning declaration or binding group.
	// Attribute recovery only after entries and shared regions have IDs:
	attribute_recoveries(*b);
	if b.fault.failure != .NONE {
		return b.fault;
	}


	index.entries = b.entries;
	index.shared_regions = b.regions;
	index.coverage = {
		kind = ifx b.reasons.count
			then .PARTIAL_SYNTAX_TRAVERSAL
			else .COMPLETE_SYNTAX_TRAVERSAL,
		reasons = b.reasons
	};
	transferred = true;
	return {};
}

layout_index_scratch :: (builder: *Index_Builder, layout: *Description_Storage, count: s64) -> bool {
	return layout_index_table(layout, *builder.parents, count)
		&& layout_index_table(layout, *builder.edges, count)
		&& layout_index_table(layout, *builder.edge_elements, count)
		&& layout_index_table(layout, *builder.outer, count)
		&& layout_index_table(layout, *builder.inner, count)
		&& layout_index_table(layout, *builder.region_ids, count)
		&& layout_index_table(layout, *builder.anchor_lists, count)
		&& layout_index_table(layout, *builder.anchor_positions, count)
		&& layout_index_table(layout, *builder.enum_mode, count)
		&& layout_index_table(layout, *builder.last_directive, count)
		&& layout_index_table(layout, *builder.entry_of_node, count);
}

layout_index_table :: (layout: *Description_Storage, table: *[]$T, count: s64) -> bool {
	if !count {
		return true;
	}


	if count < 0 || count > S64_MAX / size_of(T) {
		return false;
	}


	offset := reserve_description_storage(layout, count * size_of(T));
	if offset < 0 {
		return false;
	}


	if layout.bytes.data {
		assert(layout.used <= layout.bytes.count);
		table.* = {count = count, data = (layout.bytes.data + offset).(*T)};
	}

	return true;
}

index_edge_prefix :: (prefix: Index_Edge_Prefix, steps: []Path_Step) -> Index_Edge_Prefix {
	result := prefix;
	for steps {
		if result.count == result.steps.count {
			break;
		}

		result.steps[result.count] = it;
		result.count += 1;
	}

	return result;
}

// Records each node's single owner and owning field, looking through helper records:
link :: (b: *Index_Builder, value: Field_Value, owner: s64, prefix: Index_Edge_Prefix) {
	nodes := b.snapshot.nodes;
	if value.kind == {
		case .LIST;
			for value.elements {
				step := Path_Step.{kind = .ELEMENT, index = it_index};
				link(b, it, owner, index_edge_prefix(prefix, [step]));
			}

		case .NODE;
			child := value.node.id;
			if child == -1 {
				return;
			}


			if value.node.relationship == .ALIAS {
				if child < 0 || child >= nodes.count {
					fail(b, .INVALID_REFERENCE, "nodes", owner);
				}

				return;
			}


			if child <= owner || child >= nodes.count || b.parents[child] != -1 || !prefix.count {
				fail(b, .INVALID_REFERENCE, "nodes", owner);
				return;
			}


			b.parents[child] = owner;
			b.edges[child] = prefix.steps[0].name;
			b.edge_elements[child] = ifx prefix.count > 1 && prefix.steps[1].kind == .ELEMENT
				then prefix.steps[1].index
				else -1;

		case .HELPER;
			helper := value.helper_id;
			if helper == -1 {
				return;
			}


			if helper < 0 || helper >= b.snapshot.helpers.count {
				fail(b, .INVALID_REFERENCE, "helpers", owner);
				return;
			}


			for b.snapshot.helpers[helper].fields {
				link(b, it.value, owner, index_edge_prefix(prefix, it.path));
			}
	}
}

fail :: (b: *Index_Builder, failure: Projection_Failure, record: string, index: s64) {
	if b.fault.failure == .NONE {
		b.fault = {failure, record, index};
	}
}

field_of :: (fields: []Field_Observation, first: string, second := "") -> Field_Value {
	length := ifx second.count then 2 else 1;
	for fields {
		if it.path.count == length && it.path[0].name == first && (length == 1 || it.path[1].name == second) {
			return it.value;
		}
	}


	return {kind = .INACTIVE};
}

has_name :: (value: Field_Value, name: string) -> bool {
	return value.kind == .FLAGS && array_find(value.flags.names, name);
}

field_bytes :: (fields: []Field_Observation, first: string, second := "") -> []u8 {
	value := field_of(fields, first, second);
	return ifx value.kind == .BYTES then value.bytes;
}

try_index_append_capacity :: (b: *Index_Builder, values: *[..]$T) -> bool {
	if values.count < values.allocated {
		return true;
	}


	if values.allocated > S64_MAX / 2 {
		return false;
	}


	capacity := max(4, values.allocated * 2);
	allocator := b.storage.block_allocator;
	ok, storage := try_output_array(allocator, capacity, T);

	if !ok {
		return false;
	}


	if values.count {
		memcpy(storage.data, values.data, values.count * size_of(T));
	}

	previous := values.data;
	values.data = storage.data;
	values.allocated = storage.count;
	if previous {
		free(previous,, allocator);
	}

	return true;
}

add_reason :: (b: *Index_Builder, code: Coverage_Code, subject_node: s64, impacts: Coverage_Impact, detail: string, path: .. string) -> Coverage_Reason {
	if b.fault.failure != .NONE {
		return {};
	}


	ok, field_path := try_output_array(
		{proc = source_batch_metadata_pool_allocate, data = b.storage},
		path.count,
		Path_Step
	);

	if !ok {
		fail(b, .RESOURCE_LIMIT, "declaration_index_coverage_path", subject_node);
		return {};
	}


	reason := Coverage_Reason.{
		code = code,
		subject = {kind = .NODE, local_node_id = xx subject_node},
		impacts = impacts,
		detail_utf8 = detail,
		field_path = field_path
	};
	for path {
		reason.field_path[it_index] = {kind = .FIELD, name = it};
	}

	if !try_index_append_capacity(b, *b.reasons) {
		fail(b, .RESOURCE_LIMIT, "declaration_index_reasons", subject_node);
		return {};
	}


	array_add(*b.reasons, reason);
	return reason;
}

add_entry :: (b: *Index_Builder, entry: Index_Entry) -> u64 {
	if b.fault.failure == .RESOURCE_LIMIT {
		return 0;
	}


	id := b.entries.count.(u64);
	if !try_index_append_capacity(b, *b.entries) {
		fail(b, .RESOURCE_LIMIT, "declaration_index_entries", xx entry.declaration_node_id);
		return 0;
	}


	array_add(*b.entries, entry);
	b.entries[id].local_entry_id = id;
	return id;
}

token_is :: (b: *Index_Builder, index: s64, tag: Token_Tag) -> bool {
	return index >= 0 && index < b.snapshot.tokens.count && b.snapshot.tokens[index].tag == tag;
}

byte_tag :: (character: u8) -> Token_Tag {
	return {kind = .BYTE_CHAR, byte = character};
}

named_tag :: (name: string) -> Token_Tag {
	return {kind = .NAMED, name = name};
}

identifier_is :: (b: *Index_Builder, index: s64, name: string) -> bool {
	return token_is(b, index, named_tag("IDENT")) && b.snapshot.tokens[index].value.bytes.(string) == name;
}

// Origin from the first token's start through the last token's end, both indices already checked.
token_origin :: (b: *Index_Builder, first: s64, last: s64) -> Origin {
	tokens := b.snapshot.tokens;
	return {kind = .SOURCE, span = {tokens[first].origin.start, tokens[last].origin.end}};
}

node_origin :: (b: *Index_Builder, id: s64) -> Origin {
	record := *b.snapshot.nodes[id];
	return ifx record.has_origin
		then Origin.{kind = .SOURCE, span = record.origin}
		else Origin.{kind = .UNLOCATED, reason = .NO_SOURCE_LOCATION};
}

declaration_origin :: (b: *Index_Builder, id: s64) -> Origin {
	origin := node_origin(b, id);
	if origin.kind != .SOURCE {
		add_reason(b, .UNMAPPED_ORIGIN, id, .SOURCE_MAPPING, "The declaration has no mapped source span.");
	}

	return origin;
}

spelled_name :: (b: *Index_Builder, first: s64, last: s64, producer: []u8, form: type_of(Entry_Name.spelled.form)) -> Entry_Name {
	origin := token_origin(b, first, last);
	source := b.snapshot.source;
	spelling := string.{origin.span.end - origin.span.start, source.data + origin.span.start};
	return {
		kind = .SPELLED,
		spelled = {
			origin = origin,
			spelling_bytes = xx spelling,
			producer_name_bytes = producer,
			form = form
		}
	};
}

unmapped_name :: (b: *Index_Builder, id: s64, producer: []u8, path: .. string) -> Entry_Name {
	reason := add_reason(b, .UNMAPPED_NAME, id, .NAMES | .SOURCE_MAPPING, "The name's source tokens could not be correlated with its producer value.", ..path);
	return {
		kind = .UNMAPPED,
		unmapped = {
			producer_name_bytes = producer,
			reason = reason
		}
	};
}

visibility_of :: (b: *Index_Builder, id: s64) -> Visibility_Syntax {
	if b.fault.failure == .RESOURCE_LIMIT {
		return {};
	}


	list := b.anchor_lists[id];
	if list < 0 {
		return {};
	}


	directive := b.last_directive[list];
	if directive < 0 {
		return {scope_basis = {statement_list_node_id = list}};
	}


	tag: Scope_Directive_Tag;
	scope_type := field_of(b.snapshot.nodes[directive].fields, "scope_type");
	scope_name := ifx scope_type.kind == .ENUM then scope_type.enumeration.name;
	if scope_name == {
		case "EXPORT";		tag = .SCOPE_EXPORT;
		case "INTERNAL";	tag = .SCOPE_MODULE;
		case "FILE";		tag = .SCOPE_FILE;

		case;
			tag = .RECOVERED_UNKNOWN;
			add_reason(b, .UNKNOWN_VISIBILITY, directive, .VISIBILITY, "The scope directive has no registered tag.", "scope_type");
	}

	if b.fault.failure == .RESOURCE_LIMIT {
		return {};
	}


	ok, observations := try_output_array(
		{proc = source_batch_metadata_pool_allocate, data = b.storage},
		1,
		Origin
	);
	if !ok {
		fail(b, .RESOURCE_LIMIT, "declaration_index_visibility", id);
		return {};
	}


	observations[0] = node_origin(b, directive);
	return {
		scope_directive = tag,
		scope_basis = {statement_list_node_id = list, preceding_directive_node_id = directive},
		observations = observations
	};
}

// The `parse_declaration_node` prefix: `#program_export ["name"]`, `#no_reset`, then `$` or `$$`.
// Returns whether the prefix agrees with the recorded flags, the first token after it and the export occurrence.
// An uncorrelated export marker reports partial metadata.
correlate_prefix :: (
	b: *Index_Builder,
	id: s64,
	first: s64,
	flags: Field_Value,
	export_name: []u8
) -> (prefix_ok: bool, next_token: s64, program_export: *Program_Export_Occurrence) {
	i := first;
	export: *Program_Export_Occurrence;
	marked := token_is(b, i, byte_tag("#")) && identifier_is(b, i + 1, "program_export");
	if marked {
		allocator := Allocator.{proc = source_batch_metadata_pool_allocate, data = b.storage};
		ok, occurrences := try_output_array(allocator, 1, Program_Export_Occurrence);
		if !ok {
			fail(b, .RESOURCE_LIMIT, "declaration_index_program_export", id);
			return false, i, null;
		}


		export = occurrences.data;
		export.marker_origin = token_origin(b, i, i + 1);
		i += 2;
		if token_is(b, i, named_tag("STRING")) {
			name_ok, names := try_output_array(allocator, 1, Program_Export_Name);
			if !name_ok {
				fail(b, .RESOURCE_LIMIT, "declaration_index_program_export_name", id);
				return false, i, null;
			}


			export.name_argument = names.data;
			export.name_argument.* = {origin = token_origin(b, i, i), value_bytes = b.snapshot.tokens[i].value.bytes};
			i += 1;
		}
	}

	argument: []u8;
	if export && export.name_argument {
		argument = export.name_argument.value_bytes;
	}

	if marked != has_name(flags, "PROGRAM_EXPORT") || !bytes_equal(argument, export_name) {
		add_reason(b, .UNCORRELATED_METADATA, id, .METADATA, "The program-export flag, marker tokens and name value disagree.", "program_export_name");
		export = null;
	}

	if token_is(b, i, byte_tag("#")) && identifier_is(b, i + 1, "no_reset") {
		if !has_name(flags, "NO_RESET") {
			return false, i, export;
		}


		i += 2;
	}

	required := has_name(flags, "AUTO_VALUE_BAKE_IS_REQUIRED");
	baked := has_name(flags, "AUTO_VALUE_BAKE");
	if token_is(b, i, byte_tag("$")) {
		return required, i + 1, export;
	}


	if token_is(b, i, named_tag("DOUBLE_DOLLAR")) {
		return baked && !required, i + 1, export;
	}


	return !baked, i, export;
}

// The last name token of an operator declaration starting at `first`, or -1 when the tokens do not spell the producer's name:
operator_name_end :: (b: *Index_Builder, first: s64, name: string) -> s64 {
	open := token_is(b, first, byte_tag("[")) && token_is(b, first + 1, byte_tag("]"));
	if name == {
		case "*[]";
			star := token_is(b, first, byte_tag("*")) && token_is(b, first + 1, byte_tag("[")) && token_is(b, first + 2, byte_tag("]"));
			return ifx star then first + 2 else -1;

		case "[]=";
			return ifx open && token_is(b, first + 2, byte_tag("=")) then first + 2 else -1;

		case "[]";
			return ifx open && !token_is(b, first + 2, byte_tag("=")) then first + 1 else -1;
	}


	if name.count == 1 && find_index_from_left(SINGLE_CHARACTER_OPERATORS, name[0]) >= 0 {
		return ifx token_is(b, first, byte_tag(name[0])) then first else -1;
	}


	for NAMED_OPERATOR_SPELLINGS {
		if it.key == name {
			return ifx token_is(b, first, named_tag(it.token)) then first else -1;
		}
	}


	return -1;
}

// Each kept event marks the entries on its owner's ownership path.
// A compound's target subtree reaches only its outer context; its own syntax and shared payload reach every binding.
// Events outside every published node affect no entry.
attribute_recoveries :: (b: *Index_Builder) {
	nodes := b.snapshot.nodes;
	recoveries := b.snapshot.recoveries;
	for recoveries {
		if !it.discarded && it.owner == .UNPUBLISHED {
			// Without a published owner no entry can be shown free of this event:
			if b.entries.count {
				reason := Coverage_Reason.{code = .UNCLASSIFIED_ROUTE, impacts = .RECOVERY, detail_utf8 = RECOVERY_ATTRIBUTION_DETAIL};
				if !try_index_append_capacity(b, *b.reasons) {
					fail(b, .RESOURCE_LIMIT, "declaration_index_reasons", -1);
					return;
				}


				array_insert_at(*b.reasons, reason, 0);
				for * b.entries {
					it.recovery_status = {kind = .UNCLASSIFIED, reason = reason};
				}
			}

			return;
		}
	}


	for recoveries {
		if it.discarded || it.owner != .NODE {
			continue;
		}


		if it.owner_node_id < 0 || it.owner_node_id >= nodes.count {
			fail(b, .INVALID_REFERENCE, "recoveries", it_index);
			return;
		}


		child := -1;
		node := it.owner_node_id;
		while node >= 0 {
			entry := b.entry_of_node[node];
			if entry >= 0 {
				b.entries[entry].recovery_status.kind = .RECOVERED;
			}

			if nodes[node].kind == "COMPOUND_DECLARATION" && (child < 0 || b.edges[child] != "comma_separated_assignment") {
				for binding: b.regions[b.region_ids[node]].binding_entries {
					b.entries[binding].recovery_status.kind = .RECOVERED;
				}
			}

			child = node;
			node = b.parents[node];
		}
	}


	// An event recorded at a descendant declaration's first token, without covering earlier tokens, may belong to either builder:
	for event: recoveries {
		if event.discarded || event.owner != .NODE || event.token_span.first < event.cursor {
			continue;
		}


		for * entry: b.entries {
			node := entry.declaration_node_id.(s64);
			if entry.recovery_status.kind != .PARSED || nodes[node].token_span.first != event.cursor || node == event.owner_node_id {
				continue;
			}


			ancestor := b.parents[node];
			while ancestor >= 0 && ancestor != event.owner_node_id {
				ancestor = b.parents[ancestor];
			}

			if ancestor >= 0 {
				reason := add_reason(b, .UNCLASSIFIED_ROUTE, node, .RECOVERY, AMBIGUOUS_RECOVERY_DETAIL);
				entry.recovery_status = {kind = .UNCLASSIFIED, reason = reason};
			}
		}
	}
}

emit_declaration :: (b: *Index_Builder, id: s64) -> u64 {
	record := *b.snapshot.nodes[id];
	parent := b.parents[id];
	edge := b.edges[id];
	producer := field_bytes(record.fields, "entry", "name");
	flags := field_of(record.fields, "flags");
	header_slot := parent >= 0 && b.snapshot.nodes[parent].kind == "PROCEDURE_HEADER" && (edge == "arguments" || edge == "returns");

	name: Entry_Name;
	export: *Program_Export_Occurrence;
	if !producer.count {
		if header_slot && is_anonymous_slot(b, id) {
			name.kind = .ANONYMOUS;
			if has_name(flags, "PROGRAM_EXPORT") {
				add_reason(b, .UNCORRELATED_METADATA, id, .METADATA, "An unnamed slot carries a program-export flag.", "flags");
			}
		} else {
			name = unmapped_name(b, id, producer, "entry", "name");
		}
	} else {
		first := record.token_span.first;
		prefix_ok, next, occurrence := correlate_prefix(b, id, first, flags, field_bytes(record.fields, "program_export_name"));
		if b.fault.failure == .RESOURCE_LIMIT {
			return 0;
		}


		export = occurrence;

		last := -1;
		form: type_of(Entry_Name.spelled.form);
		start := next;
		if prefix_ok && token_is(b, next, named_tag("KEYWORD_OPERATOR")) {
			form = .OPERATOR;
			start = next + 1;
			last = operator_name_end(b, start, producer.(string));
		} else if prefix_ok && identifier_is(b, next, producer.(string)) {
			last = next;
		}

		// `parse_declaration_node` requires `:` after the name; a quick-lambda parameter is a bare identifier with no prefix:
		quick := header_slot && edge == "arguments" && next == first && form == .IDENTIFIER;
		if last >= 0 && (token_is(b, last + 1, byte_tag(":")) || quick) {
			name = spelled_name(b, start, last, producer, form);
		} else {
			name = unmapped_name(b, id, producer, "entry", "name");
		}
	}

	return add_entry(
		b,
		{
			declaration_node_id = xx id,
			name = name,
			syntax_kind = .DECLARATION,
			declaration_origin = declaration_origin(b, id),
			container = b.outer[id],
			visibility_syntax = visibility_of(b, id),
			program_export_syntax = export
		}
	);
}

// An unnamed type-only parameter or return slot: its declaration starts at its type and has no value:
is_anonymous_slot :: (b: *Index_Builder, id: s64) -> bool {
	record := *b.snapshot.nodes[id];
	type_inst := field_of(record.fields, "type_inst");
	expression := field_of(record.fields, "expression");
	return type_inst.kind == .NODE && type_inst.node.id > id && expression.kind == .NODE && expression.node.id == -1
		&& b.snapshot.nodes[type_inst.node.id].token_span.first == record.token_span.first;
}

// Declared targets follow the recorded tokens: `.DECLARE`, or no modifier under a shared `:`:
emit_compound :: (b: *Index_Builder, id: s64) {
	nodes := b.snapshot.nodes;
	tokens := b.snapshot.tokens;
	record := *nodes[id];
	comma_field := field_of(record.fields, "comma_separated_assignment");
	properties_field := field_of(record.fields, "declaration_properties");
	comma := ifx comma_field.kind == .NODE then comma_field.node.id;
	properties := ifx properties_field.kind == .NODE then properties_field.node.id;
	if comma <= id || properties <= id || comma >= nodes.count || properties >= nodes.count {
		fail(b, .INVALID_REFERENCE, "nodes", id);
		return;
	}


	operator_field := field_of(record.fields, "operator_type");
	operator_index := field_of(record.fields, "operator_token");
	if operator_field.kind != .OPERATOR || operator_index.kind != .SIGNED {
		fail(b, .CONFLICTING_EVIDENCE, "operator_token", id);
		return;
	}


	shared := operator_field.operator_tag;
	operator_token := operator_index.signed;
	declares := shared == byte_tag(0);
	expected: Token_Tag;
	if declares {
		expected = byte_tag(":");
	} else if shared == byte_tag("=") {
		expected = shared;
	} else {
		for ASSIGNMENT_OPERATOR_TOKENS {
			if shared == named_tag(it.key) {
				expected = named_tag(it.token);
			}
		}
	}

	// -1 means recovery inserted the shared `:`:
	if (operator_token == -1 && !declares) || (operator_token != -1 && !token_is(b, operator_token, expected)) {
		fail(b, .CONFLICTING_EVIDENCE, "operator_token", id);
		return;
	}


	properties_record := *nodes[properties];
	flags := field_of(properties_record.fields, "flags");
	prefix_ok, _, export := correlate_prefix(
		b,
		properties,
		record.token_span.first,
		flags,
		field_bytes(properties_record.fields, "program_export_name")
	);
	if b.fault.failure == .RESOURCE_LIMIT {
		return;
	}


	if !prefix_ok {
		add_reason(
			b,
			.UNCORRELATED_METADATA,
			properties,
			.METADATA,
			"The compound prefix tokens and declaration flags disagree.",
			"flags"
		);
	}

	region_id := b.regions.count;
	bindings: [..]u64;
	bindings_transferred := false;
	defer {
		if !bindings_transferred && bindings.data {
			free(bindings.data,, b.storage.block_allocator);
		}
	}

	arguments_field := field_of(nodes[comma].fields, "arguments");
	arguments := ifx arguments_field.kind == .LIST then arguments_field.elements;
	for value: arguments {
		if value.kind != .HELPER || value.helper_id < 0 || value.helper_id >= b.snapshot.helpers.count {
			fail(b, .INVALID_REFERENCE, "helpers", id);
			return;
		}


		helper := b.snapshot.helpers[value.helper_id].fields;
		target_field := field_of(helper, "node");
		modifier_field := field_of(helper, "modifier");
		modifier_index := field_of(helper, "modifier_token");
		separator_index := field_of(helper, "separator_token");
		if target_field.kind != .NODE || modifier_field.kind != .ENUM || modifier_index.kind != .SIGNED || separator_index.kind != .SIGNED {
			fail(b, .CONFLICTING_EVIDENCE, "Parser_Comma_Separated_Argument", value.helper_id);
			return;
		}


		target := target_field.node.id;
		modifier := modifier_field.enumeration.name;
		modifier_token := modifier_index.signed;
		separator_token := separator_index.signed;
		modifier_ok := ifx modifier == "DECLARE"
			then token_is(b, modifier_token, byte_tag(":"))
			else ifx modifier == "ASSIGN"
				then token_is(b, modifier_token, byte_tag("="))
				else modifier_token == -1;

		// The last target has no separator unless recovery stopped after its comma:
		separator_ok := (
			token_is(b, separator_token, byte_tag(","))
			|| (separator_token == -1 && it_index == arguments.count - 1)
		);
		if !modifier_ok || !separator_ok || target <= comma || target >= nodes.count {
			fail(b, .CONFLICTING_EVIDENCE, "Parser_Comma_Separated_Argument", value.helper_id);
			return;
		}


		declared := modifier == "DECLARE" || (modifier == "NONE" && declares);
		// The builder diagnoses a declared target that is not an identifier and binds nothing for it:
		if !declared || nodes[target].kind != "IDENT" {
			continue;
		}


		target_record := *nodes[target];
		producer := field_bytes(target_record.fields, "name");
		span := target_record.token_span;
		name := ifx span.one_past_last == span.first + 1 && identifier_is(b, span.first, producer.(string))
			then spelled_name(b, span.first, span.first, producer, .IDENTIFIER)
			else unmapped_name(b, target, producer, "name");

		entry := add_entry(
			b,
			{
				declaration_node_id = xx id,
				name = name,
				syntax_kind = .COMPOUND_BINDING,
				declaration_origin = node_origin(b, id),
				container = b.outer[id],
				visibility_syntax = visibility_of(b, id),
				program_export_syntax = export
			}
		);
		if b.fault.failure == .RESOURCE_LIMIT {
			return;
		}


		if !try_index_append_capacity(b, *bindings) {
			fail(b, .RESOURCE_LIMIT, "declaration_index_bindings", id);
			return;
		}


		array_add(*bindings, entry);
	}

	if !record.has_origin {
		add_reason(b, .UNMAPPED_ORIGIN, id, .SOURCE_MAPPING, "The compound declaration has no mapped source span.");
	}

	if b.fault.failure == .RESOURCE_LIMIT {
		return;
	}


	if !try_index_append_capacity(b, *b.regions) {
		fail(b, .RESOURCE_LIMIT, "declaration_index_regions", id);
		return;
	}


	array_add(
		*b.regions,
		{
			local_region_id = xx region_id,
			compound_node_id = xx id,
			parent_container = b.outer[id],
			binding_entries = bindings
		}
	);
	bindings_transferred = true;
	b.region_ids[id] = region_id;
}

// `parse_enum_member` builds a bare member from exactly `IDENT ;`:
emit_enum_member :: (b: *Index_Builder, id: s64) {
	record := *b.snapshot.nodes[id];
	producer := field_bytes(record.fields, "name");
	first := record.token_span.first;
	if record.token_span.one_past_last != first + 1 || !identifier_is(b, first, producer.(string)) || !token_is(b, first + 1, byte_tag(";")) {
		add_reason(b, .UNCLASSIFIED_ROUTE, id, .DECLARATION_SET | .NAMES, "An identifier statement in an enum body lacks bare-member evidence.");
		return;
	}


	add_entry(
		b,
		{
			declaration_node_id = xx id,
			name = spelled_name(b, first, first, producer, .IDENTIFIER),
			syntax_kind = .ENUM_MEMBER,
			declaration_origin = declaration_origin(b, id),
			container = b.outer[id],
			visibility_syntax = visibility_of(b, id)
		}
	);

	if b.fault.failure == .NONE {
		b.entry_of_node[id] = b.entries.count - 1;
	}
}

// Enum-member mode runs along the enum body and the branches of non-switch static ifs that are direct statements of such a block:
is_enum_member_block :: (b: *Index_Builder, id: s64) -> bool {
	parent := b.parents[id];
	if parent < 0 {
		return false;
	}


	nodes := b.snapshot.nodes;
	edge := b.edges[id];
	if nodes[parent].kind == "ENUM" {
		return edge == "block";
	}


	if nodes[parent].kind != "IF" || (edge != "then_block" && edge != "else_block") {
		return false;
	}


	flags := field_of(nodes[parent].fields, "if_flags");
	statement_list := b.parents[parent];
	return has_name(flags, "IS_STATIC") && !has_name(flags, "IS_SWITCH_STATEMENT")
		&& statement_list >= 0 && nodes[statement_list].kind == "BLOCK" && b.edges[parent] == "statements"
		&& b.enum_mode[statement_list];
}
