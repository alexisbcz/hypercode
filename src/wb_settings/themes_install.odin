// Installing themes from a file, and choosing one of the new themes. Written for Hypercode.
package wb_settings

import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private)
Package_Job :: struct {
	paths:   []string, // owned
	folders: bool, // unpacked extensions, else files
	themes:  string,
}

@(private)
Package_Results :: struct {
	list: []Installed_Package,
}

@(private)
package_results_destroy :: proc(r: ^Package_Results) {
	if r == nil do return
	for p in r.list do installed_package_destroy(p)
	delete(r.list, heap())
	free(r, heap())
}

// Installs one after the other. The caller of the promise gets the results.
@(private)
install_themes :: proc(paths: []string, folders: bool) -> ^base.Promise(^Package_Results) {
	j := new_clone(Package_Job{paths = clone_strings(paths), folders = folders, themes = strings.clone(wb.application().paths.themes, heap())}, heap())
	return base.promise_from_job(j, proc(data: rawptr, _: ^base.Job) -> (^Package_Results, base.Error) {
		j := (^Package_Job)(data)
		r := new(Package_Results, heap())
		r.list = make([]Installed_Package, len(j.paths), heap())
		for path, i in j.paths {
			lower := strings.to_lower(path, context.temp_allocator)
			if j.folders do r.list[i] = install_unpacked(path, j.themes)
			else if strings.has_suffix(lower, ".vsix") || strings.has_suffix(lower, ".zip") do r.list[i] = install_archive(path, j.themes)
			else do r.list[i] = install_theme_file(path, j.themes)
		}
		return r, nil
	}, proc(data: rawptr) {
		j := (^Package_Job)(data)
		free_strings(j.paths)
		delete(j.themes, heap())
		free(j, heap())
	})
}

// The command: a file dialog, or the paths of the arguments.
@(private)
install_theme_command :: proc(_: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
	if path := wb.sh_arg_string(args, 0); path != "" {
		start_install(w, {path})
		return nil
	}
	filters := [?]platform.File_Filter{{name = "Themes", extensions = THEME_EXTENSIONS[:]}}
	files := w.services.file_dialog
	p := files.show_open_dialog(files.data, {title = "Install Color or Icon Theme", open_label = {with_mnemonic = "&&Install"}, can_select_files = true, can_select_many = true, filters = filters[:]})
	defer base.promise_release(p)
	_ = wb.sh_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, uris: []base.Uri, err: base.Error) {
		w := wb.application_get_window(int(uintptr(data)))
		if w == nil do return
		if err != nil {
			wb.sh_report(w, err)
			return
		}
		paths := make([]string, len(uris), context.temp_allocator)
		for uri, i in uris do paths[i] = base.uri_fs_path(uri, context.temp_allocator)
		if len(paths) > 0 do start_install(w, paths)
	})
	return nil
}

@(private = "file")
THEME_EXTENSIONS := [?]string{"vsix", "json", "jsonc"}

@(private = "file")
Install :: struct {
	window: int,
	paths:  []string,
}

@(private = "file")
start_install :: proc(w: ^wb.Workbench, paths: []string) {
	i := new_clone(Install{w.id, clone_strings(paths)}, heap())
	// A theme file may be one that the user has changed by hand
	replaced := make([dynamic]string, context.temp_allocator)
	for path in paths do if !strings.has_suffix(path, ".vsix") do if entry := theme_file_target(path, wb.application().paths.themes); entry != "" do append(&replaced, entry)
	if len(replaced) == 0 {
		run_install(i, w)
		return
	}
	ask(w, .Question, "Replace the theme that is installed?", joined("The themes folder already has: ", strings.join(replaced[:], ", ", context.temp_allocator)), {"Replace"}, i, proc(data: rawptr, w: ^wb.Workbench, choice: int) {
		i := (^Install)(data)
		if choice == 0 && w != nil do run_install(i, w)
		else do install_free(i)
	})
}

@(private = "file")
install_free :: proc(data: rawptr) {
	i := (^Install)(data)
	free_strings(i.paths)
	free(i, heap())
}

@(private = "file")
run_install :: proc(i: ^Install, w: ^wb.Workbench) {
	p := install_themes(i.paths, false)
	defer base.promise_release(p)
	settled_then(p, i, proc(data: rawptr, results: ^Package_Results, err: base.Error) {
		i := (^Install)(data)
		defer install_free(i)
		defer package_results_destroy(results)
		w := wb.application_get_window(i.window)
		if results == nil {
			if w != nil do wb.sh_report(w, err)
			return
		}
		folders := make([dynamic]string, context.temp_allocator)
		for r in results.list {
			if r.folder != "" do append(&folders, r.folder)
			if w == nil || r.problem == "" do continue
			if r.folder == "" do platform.notification_service_error(w.services.notification, joined("'", r.name, "' was not installed. ", r.problem))
			else do platform.notification_service_warn(w.services.notification, joined("Some themes of '", r.name, "' were left out. ", r.problem))
		}
		if len(folders) > 0 do themes_changed(i.window, folders[:])
	})
}

// Reads the themes folder again, then offers the themes of the new entries.
@(private = "file")
themes_changed :: proc(window: int, folders: []string) {
	i := new_clone(Install{window, clone_strings(folders)}, heap())
	p := wb.application_reload_themes()
	defer base.promise_release(p)
	settled_then(p, i, proc(data: rawptr, _: struct{}, _: base.Error) {
		i := (^Install)(data)
		defer install_free(i)
		if w := wb.application_get_window(i.window); w != nil do offer_themes(w, i.paths)
	})
}

@(private = "file")
offer_themes :: proc(w: ^wb.Workbench, folders: []string) {
	Offer :: struct {
		name:  string,
		kind:  wb.Installed_Theme_Kind,
		light: bool,
	}
	choices := make([dynamic]Choice, context.temp_allocator)
	offers := make([dynamic]Offer, heap())
	for kind in wb.Installed_Theme_Kind {
		has_title := false
		for t in wb.application_installed_themes() {
			is_new := false
			for f in folders do is_new |= f == t.folder
			if !is_new || t.kind != kind do continue
			if !has_title {
				has_title = true
				append(&choices, Choice{label = "Color Themes" if kind == .Color else "File Icon Themes", is_group = true})
				append(&offers, Offer{})
			}
			append(&choices, Choice{label = t.label, description = "light" if t.scheme == .Light else "dark" if t.scheme == .Dark else ""})
			append(&offers, Offer{strings.clone(t.name, heap()), kind, t.scheme == .Light})
		}
	}
	if len(choices) == 0 {
		delete(offers)
		platform.notification_service_warn(w.services.notification, "The files were installed, but there is no usable theme in them.")
		return
	}
	kept := new_clone(offers, heap())
	choose_from(w, choices[:], {title = "The themes are installed", placeholder = "Select the theme to use now, or press Escape to keep the current one"}, kept, proc(data: rawptr, w: ^wb.Workbench, chosen: []int, ok: bool) {
		offers := (^[dynamic]Offer)(data)
		if ok && len(chosen) > 0 {
			o := offers[chosen[0]]
			key := "workbench.iconTheme"
			if o.kind == .Color {
				key = "workbench.colorTheme"
				if wb.sh_bool(w, "window.autoDetectColorScheme") do key = "workbench.preferredLightColorTheme" if o.light else "workbench.preferredDarkColorTheme"
			}
			if o.name != "" do wb.setting_update(w, key, o.name)
		}
		for o in offers do delete(o.name, heap())
		delete(offers^)
		free(offers, heap())
	})
}
