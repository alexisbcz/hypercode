package wb_language

// Everything of this package. Call it once, inside of the `register` procedure of workbench.application_run.
register_language :: proc() {
	register_servers()
	register_server_view()
	register_problems()
	register_outline()
	register_symbol_quick_access()
	register_format()
	register_markdown_highlight()
	register_markdown_preview()
}
