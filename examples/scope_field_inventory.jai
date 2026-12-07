#import "Basic";
#import "Compiler";

main :: () {
	for Type.[
		Code_Node,
		Code_Directive_Set_Scope,
		Code_Directive_Get_Scope,
		Code_Directive_Bind_Scope,
		Code_Directive_Insert,
		Code_Defer,
		Code_Push_Context,
		Code_Return,
	] {
		record := it.(*Type_Info_Struct);
		print("%:\n", record.name);
		for record.members {
			if it.offset_in_bytes >= 0 {
				print("\t%: %\n", it.name, type_to_string(it.type));
			}
		}
	}
}
