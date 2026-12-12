/*
This is the standalone parser entry point for tools that need Jai syntax without running a compiler build.
It keeps source inspection independent of compiler execution and of the service's scheduling and storage policies.

The module parameters choose which lexical details and instrumentation callers pay for.
The lexer, parser, and resolver are loaded into one module so they can share syntax and source representations without a translation layer.
*/

#module_parameters(
	ENABLE_TRIVIA			:= false,
	EVALUATE_STRING_ESCAPES	:= true,
	INTERN_IDENTIFIERS		:= false,
	USE_SIMD				:= true,
	TRACK_AST_REUSE			:= false
);

#load "lexer.jai";		// digest: lexer
#load "parser.jai";		// digest: parser
#load "resolution.jai";	// digest: parser
