// Ported from vscode/src/vs/base/common/keybindingLabels.ts (MIT)
package base

import "core:strings"

Modifier_Labels :: struct {
	ctrl_key, shift_key, alt_key, meta_key: string,
	separator:                              string,
}

Modifier_Label_Provider :: struct {
	modifier_labels: [Operating_System]Modifier_Labels,
}

// Prints modifiers in a suitable format for displaying in the UI.
@(rodata)
ui_label_provider := Modifier_Label_Provider {
	{
		.Macintosh = {"\u2303", "⇧", "⌥", "⌘", ""},
		.Windows = {"Ctrl", "Shift", "Alt", "Windows", "+"},
		.Linux = {"Ctrl", "Shift", "Alt", "Super", "+"},
	},
}

// Prints modifiers in a suitable format for ARIA.
@(rodata)
aria_label_provider := Modifier_Label_Provider {
	{
		.Macintosh = {"Control", "Shift", "Option", "Command", "+"},
		.Windows = {"Control", "Shift", "Alt", "Windows", "+"},
		.Linux = {"Control", "Shift", "Alt", "Super", "+"},
	},
}

// Prints modifiers in a suitable format for user settings.
@(rodata)
user_settings_label_provider := Modifier_Label_Provider {
	{
		.Macintosh = {"ctrl", "shift", "alt", "cmd", "+"},
		.Windows = {"ctrl", "shift", "alt", "win", "+"},
		.Linux = {"ctrl", "shift", "alt", "meta", "+"},
	},
}

// T is a chord with `using modifiers: Modifiers`. The result is nil if there are no chords, or if `key_label_provider`
// returns nil for one of them (this keybinding cannot be expressed). The strings it returns are only read during the call.
modifier_label_provider_to_label :: proc(
	p: ^Modifier_Label_Provider,
	os: Operating_System,
	chords: []$T,
	data: rawptr,
	key_label_provider: proc(data: rawptr, keybinding: T) -> Maybe(string),
	allocator := context.allocator,
) -> Maybe(string) {
	if len(chords) == 0 do return nil
	out := strings.builder_make(allocator)
	for chord, i in chords {
		key, ok := key_label_provider(data, chord).?
		if !ok {
			strings.builder_destroy(&out)
			return nil
		}
		if i > 0 do strings.write_byte(&out, ' ')
		write_chord(&out, chord.modifiers, key, p.modifier_labels[os])
	}
	return strings.to_string(out)
}

@(private = "file")
write_chord :: proc(out: ^strings.Builder, modifiers: Modifiers, key: string, labels: Modifier_Labels) {
	// Ctrl-Shift-Alt-Meta, then the actual key
	parts: [5]string
	n := 0
	add :: proc(parts: ^[5]string, n: ^int, s: string) {
		parts[n^] = s
		n^ += 1
	}
	if modifiers.ctrl_key do add(&parts, &n, labels.ctrl_key)
	if modifiers.shift_key do add(&parts, &n, labels.shift_key)
	if modifiers.alt_key do add(&parts, &n, labels.alt_key)
	if modifiers.meta_key do add(&parts, &n, labels.meta_key)
	if key != "" do add(&parts, &n, key)
	for part, i in parts[:n] {
		if i > 0 do strings.write_string(out, labels.separator)
		strings.write_string(out, part)
	}
}
