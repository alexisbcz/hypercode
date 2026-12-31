// All keybindings and commands as rows, and the search. Behaviour follows
// vscode/src/vs/workbench/services/preferences/browser/keybindingsEditorModel.ts (MIT).
package wb_settings

import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

Keybinding_Source :: enum u8 {
	Default,
	User,
}

// Strings live in the arena of the model; `resolved` is borrowed until the keybindings change.
Keybinding_Entry :: struct {
	command:       string,
	title:         string, // "" when the command has none
	keybinding:    Maybe(base.Resolved_Keybinding),
	label:         string, // "⌘K ⌘S"
	aria_label:    string,
	user_label:    string, // as in keybindings.json: "cmd+k cmd+s"
	is_wysiwyg:    bool, // false: the file names another key than the one on this keyboard layout
	when_:         string,
	source:        Keybinding_Source,
	args:          base.Js_Value, // borrowed
	system_wide:   bool,
}

Keybindings_Model :: struct {
	arena:         virtual.Arena,
	by_precedence: []^Keybinding_Entry, // the last one wins
	sorted:        []^Keybinding_Entry,
}

@(private)
keybindings_model_create :: proc(w: ^wb.Workbench) -> ^Keybindings_Model {
	m := new(Keybindings_Model, heap())
	err := virtual.arena_init_growing(&m.arena)
	assert(err == nil, "out of memory")
	a := virtual.arena_allocator(&m.arena)
	entries := make([dynamic]^Keybinding_Entry, a)
	bound := make(map[string]bool, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	add :: proc(entries: ^[dynamic]^Keybinding_Entry, seen: ^map[string]bool, e: Keybinding_Entry) {
		id := joined(e.command, "\x00", e.user_label, "\x00", e.when_, "\x00", "u" if e.source == .User else "d", "s" if e.system_wide else "")
		if id in seen do return
		seen[id] = true
		append(entries, new_clone(e, entries.allocator))
	}
	for item in platform.keybinding_service_get_keybindings(w.services.keybindings) {
		if item.command == "" do continue
		e := Keybinding_Entry {
			command = strings.clone(item.command, a), title = command_title(item.command, a), source = .Default if item.is_default else .User, args = item.command_args,
			system_wide = item.system_wide, is_wysiwyg = true, keybinding = item.resolved_keybinding,
		}
		if item.when_ != nil do e.when_ = platform.context_key_expression_serialize(item.when_, a)
		if k, ok := item.resolved_keybinding.?; ok {
			e.label = k.get_label(k.data, a).? or_else ""
			e.aria_label = k.get_aria_label(k.data, a).? or_else ""
			e.user_label = k.get_user_settings_label(k.data, a).? or_else ""
			e.is_wysiwyg = k.is_wysiwyg(k.data)
		}
		add(&entries, &seen, e)
		bound[e.command] = true
	}
	has_default := make(map[string]bool, context.temp_allocator)
	for item in platform.keybinding_service_get_default_keybindings(w.services.keybindings) do has_default[item.command] = true
	add_unbound :: proc(entries: ^[dynamic]^Keybinding_Entry, seen, bound, has_default: ^map[string]bool, id: string) {
		if id == "" || id in bound || id[0] == '_' || strings.has_prefix(id, "vscode.") do return
		bound[id] = true
		add(entries, seen, {command = strings.clone(id, entries.allocator), title = command_title(id, entries.allocator), source = .User if id in has_default else .Default, is_wysiwyg = true})
	}
	for id in platform.menu_registry_get_command_ids(context.temp_allocator) do add_unbound(&entries, &seen, &bound, &has_default, id)
	for c in platform.commands_registry_get_commands(context.temp_allocator) do add_unbound(&entries, &seen, &bound, &has_default, c.id)
	m.by_precedence = entries[:]
	m.sorted = slice.clone(entries[:], a)
	slice.stable_sort_by(m.sorted, proc(x, y: ^Keybinding_Entry) -> bool {
		if (x.label != "") != (y.label != "") do return x.label != ""
		if (x.title != "") != (y.title != "") do return x.title != ""
		if order := compare_folded(x.title, y.title); order != 0 do return order < 0
		if x.command != y.command do return compare_folded(x.command, y.command) < 0
		return x.source == .User && y.source == .Default
	})
	return m
}

@(private = "file")
compare_folded :: proc(a, b: string) -> int {
	return strings.compare(strings.to_lower(a, context.temp_allocator), strings.to_lower(b, context.temp_allocator))
}

@(private)
keybindings_model_destroy :: proc(m: ^Keybindings_Model) {
	if m == nil do return
	virtual.arena_destroy(&m.arena)
	free(m, heap())
}

@(private)
command_title :: proc(id: string, allocator := context.temp_allocator) -> string {
	action, ok := platform.menu_registry_get_command(id)
	if !ok do return ""
	if action.category.value != "" do return strings.concatenate({action.category.value, ": ", action.title.value}, allocator)
	return strings.clone(action.title.value, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Search

// A row that is found, with the parts of the texts that match (UTF-16). Temporary.
Keybinding_Hit :: struct {
	entry:         ^Keybinding_Entry,
	in_title:      []base.Match,
	in_command:    []base.Match,
	in_when:       []base.Match,
	matches_keys:  bool,
}

// "@command:id", "@when:clause" (after a command), "@keybinding:keys", "@source:user|default", quotes for exact keys, else words.
keybindings_search :: proc(m: ^Keybindings_Model, query: string, by_precedence: bool) -> []Keybinding_Hit {
	out := make([dynamic]Keybinding_Hit, context.temp_allocator)
	entries := m.by_precedence if by_precedence else m.sorted
	text := strings.trim_space(query)
	if strings.has_prefix(text, "@command:") {
		command := strings.trim_space(text[len("@command:"):])
		clause, has_clause := "", false
		if i := strings.index(command, "+when:"); i >= 0 do command, clause, has_clause = strings.trim_space(command[:i]), strings.trim_space(command[i + len("+when:"):]), true
		for e in entries do if e.command == command && (!has_clause || e.when_ == clause) do append(&out, Keybinding_Hit{entry = e})
		return out[:]
	}
	only: Maybe(Keybinding_Source)
	if strings.has_prefix(text, "@source:") {
		rest := strings.trim_left_space(text[len("@source:"):])
		end := strings.index_byte(rest, ' ')
		name := rest if end < 0 else rest[:end]
		switch strings.to_lower(name, context.temp_allocator) {
		case "user": only = .User
		case "default", "system": only = .Default
		}
		text = "" if end < 0 else strings.trim_space(rest[end:])
	}
	if strings.has_prefix(text, "@keybinding:") {
		text = strings.trim_space(text[len("@keybinding:"):])
		if !strings.has_prefix(text, "\"") do text = joined("\"", text, "\"")
	}
	is_exact := len(text) > 1 && text[0] == '"' && text[len(text) - 1] == '"'
	text = strings.trim_space(strings.trim(text, "\""))
	words := strings.fields(text, context.temp_allocator)
	keys := make([dynamic]string, context.temp_allocator)
	for word in words {
		if word == "+" {
			append(&keys, word)
			continue
		}
		for part in strings.split(word, "+", context.temp_allocator) do if part != "" do append(&keys, strings.to_lower(part, context.temp_allocator))
		if strings.has_suffix(word, "++") do append(&keys, "+")
	}
	for e in entries {
		if source, ok := only.?; ok && e.source != source do continue
		if text == "" {
			append(&out, Keybinding_Hit{entry = e})
			continue
		}
		hit := Keybinding_Hit{entry = e}
		found := false
		if k, ok := e.keybinding.?; ok && keys_match(e, k, text, keys[:], is_exact) do hit.matches_keys, found = true, true
		if !is_exact {
			hit.in_title = words_in(words, e.title)
			hit.in_command = words_in(words, e.command)
			hit.in_when = words_in(words, e.when_)
			found |= hit.in_title != nil || hit.in_command != nil || hit.in_when != nil || strings.equal_fold(text, "user") && e.source == .User || strings.equal_fold(text, "default") && e.source == .Default
		}
		if found do append(&out, hit)
	}
	return out[:]
}

// All words must be in the text, each at the start of a word or as camel case. nil = no match.
@(private = "file")
words_in :: proc(words: []string, text: string) -> []base.Match {
	if text == "" || len(words) == 0 do return nil
	out := make([dynamic]base.Match, context.temp_allocator)
	target := to16(text)
	for word in words {
		matches, ok := base.matches_words(to16(word), target, context.temp_allocator)
		if !ok do matches, ok = base.matches_fuzzy(to16(word), target, false, context.temp_allocator) // camel case, or a part of the text
		if !ok do return nil
		append(&out, ..matches)
	}
	slice.sort_by(out[:], proc(a, b: base.Match) -> bool {return a.start < b.start})
	// Overlapping parts become one
	merged := make([dynamic]base.Match, context.temp_allocator)
	for x in out {
		if len(merged) > 0 && x.start <= merged[len(merged) - 1].end do merged[len(merged) - 1].end = max(merged[len(merged) - 1].end, x.end)
		else do append(&merged, x)
	}
	return merged[:] if len(merged) > 0 else nil
}

@(private = "file")
Part :: enum u8 {
	Ctrl,
	Shift,
	Alt,
	Meta,
	Key,
}

@(private = "file")
part_of :: proc(word: string) -> Part {
	switch word {
	case "ctrl", "control", "⌃": return .Ctrl
	case "shift", "⇧": return .Shift
	case "alt", "option", "⌥": return .Alt
	case "cmd", "command", "meta", "⌘", "win", "windows", "super": return .Meta
	}
	return .Key
}

@(private = "file")
keys_match :: proc(e: ^Keybinding_Entry, k: base.Resolved_Keybinding, text: string, keys: []string, is_exact: bool) -> bool {
	if strings.equal_fold(text, e.user_label) || strings.equal_fold(text, e.aria_label) || strings.equal_fold(text, e.label) do return true
	if len(keys) == 0 do return false
	chords := k.get_chords(k.data, context.temp_allocator)
	if len(chords) == 0 do return false
	parts :: proc(chord: base.Resolved_Chord) -> (set: bit_set[Part]) {
		if chord.ctrl_key do set += {.Ctrl}
		if chord.shift_key do set += {.Shift}
		if chord.alt_key do set += {.Alt}
		if chord.meta_key do set += {.Meta}
		if chord.key_label != nil do set += {.Key}
		return
	}
	key_fits :: proc(chord: base.Resolved_Chord, word: string, is_exact: bool) -> bool {
		label := strings.to_lower(chord.key_label.? or_else "", context.temp_allocator)
		aria := strings.to_lower(chord.key_aria_label.? or_else "", context.temp_allocator)
		if label == "" do return false
		if label == word || aria == word do return true
		return !is_exact && len(word) > 1 && strings.has_prefix(aria, word)
	}
	// The words go through the chords; the words may start with any chord
	for first in 0 ..< len(chords) {
		at := first
		matched: bit_set[Part]
		ok := true
		complete := first == 0
		for word in keys {
			placed := false
			for !placed && at < len(chords) {
				part := part_of(word)
				if part not_in matched && part in parts(chords[at]) && (part != .Key || key_fits(chords[at], word, is_exact)) {
					matched += {part}
					placed = true
				} else if part_of(word) == .Key && .Key not_in matched || matched == {} do break
				else {
					if matched != parts(chords[at]) do complete = false
					if .Key not_in matched do break // the next chord only starts behind a key
					at += 1
					matched = {}
				}
			}
			if !placed {
				ok = false
				break
			}
		}
		if !ok do continue
		if matched != parts(chords[at]) || at != len(chords) - 1 do complete = false
		if !is_exact || complete do return true
	}
	return false
}

// Other entries that the same keys run, and whose conditions are not known to exclude each other. Temporary.
@(private)
keybinding_conflicts :: proc(m: ^Keybindings_Model, user_label: string, except: ^Keybinding_Entry = nil) -> []^Keybinding_Entry {
	out := make([dynamic]^Keybinding_Entry, context.temp_allocator)
	if user_label == "" do return nil
	for e in m.by_precedence do if e != except && e.user_label == user_label do append(&out, e)
	return out[:]
}
