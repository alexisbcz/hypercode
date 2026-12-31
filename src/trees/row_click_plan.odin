// Ported from pierrecomputer/pierre/packages/trees/src/render/rowClickPlan.ts (Apache-2.0)
package trees

Row_Selection_Change :: enum u8 {
	Single,
	Toggle,
	Range,
	Add_Range,
}

// What a click on a row does.
Row_Click_Plan :: struct {
	selection:        Row_Selection_Change,
	toggle_directory: bool,
	reveal_canonical: bool, // scroll to the row that a sticky row stands for
}

Row_Click_Input :: struct {
	shift, additive:  bool, // additive = Ctrl or Cmd
	is_sticky:        bool,
	is_directory:     bool,
	on_chevron:       bool,
	chevron_only:     bool, // Render_Options.expand_on_chevron_only
	single_selection: bool,
}

compute_row_click_plan :: proc(input: Row_Click_Input) -> (plan: Row_Click_Plan) {
	if !input.single_selection {
		if input.shift do plan.selection = .Add_Range if input.additive else .Range
		else if input.additive do plan.selection = .Toggle
	}
	plan.toggle_directory = !input.shift && !input.additive && input.is_directory && (input.on_chevron || !input.chevron_only)
	// Sticky rows are copies: every click hands over to the original row.
	plan.reveal_canonical = input.is_sticky
	return
}
