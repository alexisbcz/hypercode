// Ported from vscode/src/vs/editor/common/languageSelector.ts (MIT)
package editor_common

import "hc:base"

// Empty strings are "not given".
Language_Filter :: struct {
	language:                 string,
	scheme:                   string,
	pattern:                  union {
		string,
		base.Relative_Pattern,
	},
	notebook_type:            string,
	has_access_to_all_models: bool, // the provider also works for models that are not synchronized
	exclusive:                bool, // if it matches, no other provider is asked
	is_builtin:               bool, // sorted behind others with the same score
}

// `string | LanguageFilter | (string | LanguageFilter)[]`. nil is undefined.
Language_Selector :: union {
	string,
	Language_Filter,
	[]Language_Selector_Item,
}

Language_Selector_Item :: union {
	string,
	Language_Filter,
}

// From 0 (no match) to 10. Without a notebook its uri is nil and its type "".
language_selector_score :: proc(
	selector: Language_Selector,
	candidate_uri: base.Uri,
	candidate_language: string,
	candidate_is_synchronized: bool,
	candidate_notebook_uri: Maybe(base.Uri) = nil,
	candidate_notebook_type := "",
) -> int {
	switch s in selector {
	case string:
		return score_language(s, candidate_language, candidate_is_synchronized)
	case Language_Filter:
		return score_filter(s, candidate_uri, candidate_language, candidate_is_synchronized, candidate_notebook_uri, candidate_notebook_type)
	case []Language_Selector_Item:
		ret := 0
		for item in s {
			value := 0
			switch i in item {
			case string: value = score_language(i, candidate_language, candidate_is_synchronized)
			case Language_Filter: value = score_filter(i, candidate_uri, candidate_language, candidate_is_synchronized, candidate_notebook_uri, candidate_notebook_type)
			}
			if value == 10 do return value
			ret = max(ret, value)
		}
		return ret
	}
	return 0
}

// Shorthand notion of an outermost language filter: "*" or a language id.
@(private = "file")
score_language :: proc(language, candidate_language: string, candidate_is_synchronized: bool) -> int {
	if !candidate_is_synchronized do return 0
	if language == "*" do return 5
	return 10 if language == candidate_language else 0
}

@(private = "file")
score_filter :: proc(
	f: Language_Filter,
	uri: base.Uri,
	candidate_language: string,
	candidate_is_synchronized: bool,
	notebook_uri: Maybe(base.Uri),
	candidate_notebook_type: string,
) -> int {
	if !candidate_is_synchronized && !f.has_access_to_all_models do return 0
	candidate_uri := uri
	// The selector targets a notebook: use the notebook's uri instead of the one of the cell.
	if f.notebook_type != "" do if n, ok := notebook_uri.?; ok do candidate_uri = n

	ret := 0
	if f.scheme != "" {
		if f.scheme == candidate_uri.scheme do ret = 10
		else if f.scheme == "*" do ret = 5
		else do return 0
	}
	if f.language != "" {
		if f.language == candidate_language do ret = 10
		else if f.language == "*" do ret = max(ret, 5)
		else do return 0
	}
	if f.notebook_type != "" {
		if f.notebook_type == candidate_notebook_type do ret = 10
		else if f.notebook_type == "*" && candidate_notebook_type != "" do ret = max(ret, 5)
		else do return 0
	}
	if f.pattern != nil {
		fs_path := base.uri_fs_path(candidate_uri, context.temp_allocator)
		matches := false
		switch p in f.pattern {
		case string:
			matches = p == "" || p == fs_path || base.glob_match_pattern(p, fs_path)
			if p == "" do return ret // an empty string is no pattern
		case base.Relative_Pattern:
			// The base may have a trailing slash or `..`, which uris do not.
			normalized := base.Relative_Pattern{base.posix_normalize(p.base, context.temp_allocator), p.pattern}
			matches = base.glob_match_relative_pattern(normalized, fs_path)
		}
		if !matches do return 0
		ret = 10
	}
	return ret
}

// Adds the languages that the selector names. The strings stay borrowed from the selector.
language_selector_select_language_ids :: proc(selector: Language_Selector, into: ^base.Js_Set(string)) {
	switch s in selector {
	case string:
		base.js_set_add(into, s)
	case Language_Filter:
		if s.language != "" do base.js_set_add(into, s.language)
	case []Language_Selector_Item:
		for item in s do switch i in item {
		case string: base.js_set_add(into, i)
		case Language_Filter: if i.language != "" do base.js_set_add(into, i.language)
		}
	}
}

// Deep copy. Free with language_selector_destroy.
language_selector_clone :: proc(selector: Language_Selector, allocator := context.allocator) -> Language_Selector {
	switch s in selector {
	case string: return base.text_clone(s, allocator)
	case Language_Filter: return clone_filter(s, allocator)
	case []Language_Selector_Item:
		items := make([]Language_Selector_Item, len(s), allocator)
		for item, n in s do switch i in item {
		case string: items[n] = base.text_clone(i, allocator)
		case Language_Filter: items[n] = clone_filter(i, allocator)
		}
		return items
	}
	return nil
}

language_selector_destroy :: proc(selector: Language_Selector, allocator := context.allocator) {
	switch s in selector {
	case string: delete(s, allocator)
	case Language_Filter: destroy_filter(s, allocator)
	case []Language_Selector_Item:
		for item in s do switch i in item {
		case string: delete(i, allocator)
		case Language_Filter: destroy_filter(i, allocator)
		}
		delete(s, allocator)
	}
}

@(private = "file")
clone_filter :: proc(f: Language_Filter, allocator := context.allocator) -> Language_Filter {
	result := f
	result.language = base.text_clone(f.language, allocator)
	result.scheme = base.text_clone(f.scheme, allocator)
	result.notebook_type = base.text_clone(f.notebook_type, allocator)
	switch p in f.pattern {
	case string: result.pattern = base.text_clone(p, allocator)
	case base.Relative_Pattern: result.pattern = base.Relative_Pattern{base.text_clone(p.base, allocator), base.text_clone(p.pattern, allocator)}
	}
	return result
}

@(private = "file")
destroy_filter :: proc(f: Language_Filter, allocator := context.allocator) {
	delete(f.language, allocator)
	delete(f.scheme, allocator)
	delete(f.notebook_type, allocator)
	switch p in f.pattern {
	case string: delete(p, allocator)
	case base.Relative_Pattern:
		delete(p.base, allocator)
		delete(p.pattern, allocator)
	}
}
