// Ported from vscode/src/vs/base/common/jsonSchema.ts (MIT)
// Plain data types only. Schemas are static or belong to whoever builds them.
package base

Json_Schema_Type :: enum u8 {
	String,
	Number,
	Integer,
	Boolean,
	Null,
	Array,
	Object,
}

// nil is `undefined`.
Json_Schema_Or_Bool :: union {
	bool,
	^Json_Schema,
}
Json_Schema_Or_List :: union {
	^Json_Schema,
	[]^Json_Schema,
}
Json_Schema_Bound :: union {
	bool,
	f64,
}
// The other properties that a property requires, or a schema that must also hold.
Json_Schema_Dependency :: union {
	^Json_Schema,
	[]string,
}

Json_Schema_Severity :: enum u8 {
	Warning,
	Info,
}

Json_Schema :: struct {
	id:                           Maybe(string), // `id` or `$id`
	schema:                       Maybe(string), // `$schema`
	type:                         bit_set[Json_Schema_Type;u8], // empty: any type
	title:                        Maybe(string),
	default:                      Js_Value,
	definitions:                  Js_Map(string, ^Json_Schema),
	description:                  Maybe(string),
	properties:                   Js_Map(string, ^Json_Schema),
	pattern_properties:           Js_Map(string, ^Json_Schema),
	additional_properties:        Json_Schema_Or_Bool,
	min_properties:               Maybe(int),
	max_properties:               Maybe(int),
	dependencies:                 Js_Map(string, Json_Schema_Dependency),
	items:                        Json_Schema_Or_List,
	min_items:                    Maybe(int),
	max_items:                    Maybe(int),
	unique_items:                 Maybe(bool),
	additional_items:             Json_Schema_Or_Bool,
	pattern:                      Maybe(string), // JS regular expression
	min_length:                   Maybe(int),
	max_length:                   Maybe(int),
	minimum:                      Maybe(f64),
	maximum:                      Maybe(f64),
	exclusive_minimum:            Json_Schema_Bound,
	exclusive_maximum:            Json_Schema_Bound,
	multiple_of:                  Maybe(f64),
	required:                     []string,
	ref:                          Maybe(string), // `$ref`
	any_of:                       []^Json_Schema,
	all_of:                       []^Json_Schema,
	one_of:                       []^Json_Schema,
	not:                          ^Json_Schema,
	enum_:                        []Js_Value,
	format:                       Maybe(string),

	// schema draft 06
	const_:                       Js_Value,
	contains:                     ^Json_Schema,
	property_names:               ^Json_Schema,
	examples:                     []Js_Value,

	// schema draft 07
	comment:                      Maybe(string), // `$comment`
	if_:                          ^Json_Schema,
	then_:                        ^Json_Schema,
	else_:                        ^Json_Schema,

	// schema 2019-09
	unevaluated_properties:       Json_Schema_Or_Bool,
	unevaluated_items:            Json_Schema_Or_Bool,
	min_contains:                 Maybe(int),
	max_contains:                 Maybe(int),
	deprecated:                   Maybe(bool),
	dependent_required:           Js_Map(string, []string),
	dependent_schemas:            Js_Map(string, ^Json_Schema),
	defs:                         Js_Map(string, ^Json_Schema), // `$defs`
	anchor:                       Maybe(string), // `$anchor`
	recursive_ref:                Maybe(string), // `$recursiveRef`
	recursive_anchor:             Maybe(string), // `$recursiveAnchor`
	vocabulary:                   Js_Value, // `$vocabulary`

	// schema 2020-12
	prefix_items:                 []^Json_Schema,
	dynamic_ref:                  Maybe(string), // `$dynamicRef`
	dynamic_anchor:               Maybe(string), // `$dynamicAnchor`

	// VSCode extensions
	default_snippets:             []Json_Schema_Snippet,
	error_message:                Maybe(string),
	pattern_error_message:        Maybe(string),
	deprecation_message:          Maybe(string),
	markdown_deprecation_message: Maybe(string),
	deprecation_message_severity: Maybe(Json_Schema_Severity),
	enum_descriptions:            []string,
	markdown_enum_descriptions:   []string,
	markdown_description:         Maybe(string),
	do_not_suggest:               Maybe(bool),
	suggest_sort_text:            Maybe(string),
	allow_comments:               Maybe(bool),
	allow_trailing_commas:        Maybe(bool),
	secret:                       Maybe(bool),
}

Json_Schema_Snippet :: struct {
	label:       Maybe(string),
	description: Maybe(string),
	body:        Js_Value, // a object that will be JSON stringified
	body_text:   Maybe(string), // an already stringified JSON object that can contain new lines (\n) and tabs (\t)
}
