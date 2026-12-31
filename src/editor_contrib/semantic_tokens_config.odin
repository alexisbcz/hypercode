// Ported from vscode/src/vs/editor/contrib/semanticTokens/common/semanticTokensConfig.ts (MIT)
package editor_contrib

import ec "hc:editor_common"
import "hc:platform"

SEMANTIC_HIGHLIGHTING_SETTING_ID :: "editor.semanticHighlighting"

// The setting is true, false or "configuredByTheme".
is_semantic_coloring_enabled :: proc(services: ^platform.Services, model: ^ec.Text_Model) -> bool {
	overrides := platform.Configuration_Overrides{override_identifier = ec.text_model_get_language_id(model), resource = model.uri}
	setting := platform.configuration_service_get_value(services.configuration, SEMANTIC_HIGHLIGHTING_SETTING_ID + ".enabled", overrides)
	if enabled, ok := setting.(bool); ok do return enabled
	return platform.theme_service_get_color_theme(services.theme).semantic_highlighting
}
