// Written for Hypercode; behaviour follows vscode/extensions/git/package.json and scm/browser/scm.contribution.ts (MIT)
// Settings, colors, views, commands, keys and menus of the source control.
package wb_scm

import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import "hc:platform"
import wb "hc:workbench"

CONTAINER :: "workbench.view.scm"
CHANGES_VIEW :: "workbench.scm"
REPOSITORIES_VIEW :: "workbench.scm.repositories"
HISTORY_VIEW :: "workbench.scm.history"
FILE_HISTORY_VIEW :: "workbench.scm.fileHistory"

// For the explorer and the tabs too, see file_decoration.
ADDED_RESOURCE :: "gitDecoration.addedResourceForeground"
MODIFIED_RESOURCE :: "gitDecoration.modifiedResourceForeground"
DELETED_RESOURCE :: "gitDecoration.deletedResourceForeground"
RENAMED_RESOURCE :: "gitDecoration.renamedResourceForeground"
UNTRACKED_RESOURCE :: "gitDecoration.untrackedResourceForeground"
IGNORED_RESOURCE :: "gitDecoration.ignoredResourceForeground"
STAGE_MODIFIED_RESOURCE :: "gitDecoration.stageModifiedResourceForeground"
STAGE_DELETED_RESOURCE :: "gitDecoration.stageDeletedResourceForeground"
CONFLICTING_RESOURCE :: "gitDecoration.conflictingResourceForeground"
SUBMODULE_RESOURCE :: "gitDecoration.submoduleResourceForeground"

GUTTER_ADDED :: "editorGutter.addedBackground"
GUTTER_MODIFIED :: "editorGutter.modifiedBackground"
GUTTER_DELETED :: "editorGutter.deletedBackground"
MINIMAP_ADDED :: "minimapGutter.addedBackground"
MINIMAP_MODIFIED :: "minimapGutter.modifiedBackground"
MINIMAP_DELETED :: "minimapGutter.deletedBackground"
OVERVIEW_ADDED :: "editorOverviewRuler.addedForeground"
OVERVIEW_MODIFIED :: "editorOverviewRuler.modifiedForeground"
OVERVIEW_DELETED :: "editorOverviewRuler.deletedForeground"

GRAPH_REF :: "scmGraph.historyItemRefColor"
GRAPH_REMOTE_REF :: "scmGraph.historyItemRemoteRefColor"
GRAPH_LABEL :: "scmGraph.historyItemHoverLabelForeground"
GRAPH_LANE_1 :: "scmGraph.foreground1"
GRAPH_LANE_2 :: "scmGraph.foreground2"
GRAPH_LANE_3 :: "scmGraph.foreground3"
GRAPH_LANE_4 :: "scmGraph.foreground4"
GRAPH_LANE_5 :: "scmGraph.foreground5"
BLAME_FOREGROUND :: "git.blame.editorDecorationForeground"

@(private = "file")
CMD :: base.KEY_MOD_CTRL_CMD
@(private = "file")
SHIFT :: base.KEY_MOD_SHIFT
@(private = "file")
ALT :: base.KEY_MOD_ALT
@(private = "file")
CTRL :: base.KEY_MOD_WIN_CTRL when base.IS_MACINTOSH else base.KEY_MOD_CTRL_CMD

@(private = "file")
code :: proc(k: base.Key_Code) -> u32 {return u32(k)}
@(private = "file")
has :: proc(key: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_has(key)}
@(private = "file")
is :: proc(key, value: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_equals(key, value)}
@(private = "file")
not :: proc(key: string) -> ^platform.Context_Key_Expression {return platform.context_key_expr_not(key)}
@(private = "file")
both :: proc(parts: ..^platform.Context_Key_Expression) -> ^platform.Context_Key_Expression {return platform.context_key_expr_and(..parts)}

// Once, before the first window opens.
register_scm :: proc() {
	register_scm_colors()
	register_scm_settings()
	wb.register_feature({id = FEATURE_ID, phase = .Starting, create = scm_create, destroy = scm_destroy})
	wb.register_editor_pane({id = REVIEW_INPUT_ID, name = "Changes", input_types = {REVIEW_INPUT_ID}, create = review_pane_create})
	wb.register_editor_pane({id = MERGE_INPUT_ID, name = "Merge Editor", input_types = {MERGE_INPUT_ID}, create = merge_pane_create})
	register_scm_views()
	register_change_commands()
	register_branch_commands()
	register_remote_commands()
	register_view_commands()
	register_editor_commands()
}

// ---------------------------------------------------------------------------------------------------------------------
// Colors

@(private = "file")
register_scm_colors :: proc() {
	color :: proc(id, light, dark, contrast, contrast_light, description: string) {
		platform.register_color(id, platform.Color_Defaults{.Light = light, .Dark = dark, .High_Contrast_Dark = contrast, .High_Contrast_Light = contrast_light}, description)
	}
	color(ADDED_RESOURCE, "#587c0c", "#81b88b", "#a1e3ad", "#374e06", "Color for added resources.")
	color(MODIFIED_RESOURCE, "#895503", "#E2C08D", "#E2C08D", "#895503", "Color for modified resources.")
	color(DELETED_RESOURCE, "#ad0707", "#c74e39", "#c74e39", "#ad0707", "Color for deleted resources.")
	color(RENAMED_RESOURCE, "#007100", "#73C991", "#73C991", "#007100", "Color for renamed or copied resources.")
	color(UNTRACKED_RESOURCE, "#007100", "#73C991", "#73C991", "#007100", "Color for untracked resources.")
	color(IGNORED_RESOURCE, "#8E8E90", "#8C8C8C", "#A7A8A9", "#8e8e90", "Color for ignored resources.")
	color(STAGE_MODIFIED_RESOURCE, "#895503", "#E2C08D", "#E2C08D", "#895503", "Color for modified resources which have been staged.")
	color(STAGE_DELETED_RESOURCE, "#ad0707", "#c74e39", "#c74e39", "#ad0707", "Color for deleted resources which have been staged.")
	color(CONFLICTING_RESOURCE, "#ad0707", "#e4676b", "#c74e39", "#ad0707", "Color for resources with conflicts.")
	color(SUBMODULE_RESOURCE, "#1258a7", "#8db9e2", "#8db9e2", "#1258a7", "Color for submodule resources.")
	color(GUTTER_MODIFIED, "#2090D3", "#1B81A8", "#1B81A8", "#2090D3", "Editor gutter background color for lines that are modified.")
	color(GUTTER_ADDED, "#48985D", "#487E02", "#487E02", "#48985D", "Editor gutter background color for lines that are added.")
	platform.register_color(GUTTER_DELETED, platform.EDITOR_ERROR_FOREGROUND, "Editor gutter background color for lines that are deleted.")
	platform.register_color(MINIMAP_MODIFIED, GUTTER_MODIFIED, "Minimap gutter background color for lines that are modified.")
	platform.register_color(MINIMAP_ADDED, GUTTER_ADDED, "Minimap gutter background color for lines that are added.")
	platform.register_color(MINIMAP_DELETED, GUTTER_DELETED, "Minimap gutter background color for lines that are deleted.")
	platform.register_color(OVERVIEW_MODIFIED, platform.color_value_transparent(GUTTER_MODIFIED, 0.6), "Overview ruler marker color for modified content.")
	platform.register_color(OVERVIEW_ADDED, platform.color_value_transparent(GUTTER_ADDED, 0.6), "Overview ruler marker color for added content.")
	platform.register_color(OVERVIEW_DELETED, platform.color_value_transparent(GUTTER_DELETED, 0.6), "Overview ruler marker color for deleted content.")
	platform.register_color(GRAPH_REF, platform.CHARTS_BLUE, "History item reference color.")
	platform.register_color(GRAPH_REMOTE_REF, platform.CHARTS_PURPLE, "History item remote reference color.")
	platform.register_color(GRAPH_LABEL, "panel.background", "History item hover label foreground color.")
	platform.register_color(GRAPH_LANE_1, "#FFB000", "Source control graph foreground color (1).")
	platform.register_color(GRAPH_LANE_2, "#DC267F", "Source control graph foreground color (2).")
	platform.register_color(GRAPH_LANE_3, "#994F00", "Source control graph foreground color (3).")
	platform.register_color(GRAPH_LANE_4, "#40B0A6", "Source control graph foreground color (4).")
	platform.register_color(GRAPH_LANE_5, "#B66DFF", "Source control graph foreground color (5).")
	platform.register_color(BLAME_FOREGROUND, "editorCodeLens.foreground", "Color for the blame editor decoration.")
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

@(private = "file")
Values :: []base.Js_Value

// These live as long as the program: schemas borrow them.
@(private = "file")
AUTOFETCH := [?]base.Js_Value{"false", "true", "all"}
@(private = "file")
AUTOFETCH_TEXTS := [?]string{"Do not fetch.", "Fetch from the default remote of the repository.", "Fetch from all remotes."}
@(private = "file")
DETECTION := [?]base.Js_Value{"true", "false", "subFolders", "openEditors"}
@(private = "file")
DETECTION_TEXTS := [?]string{"Scan for both subfolders of the current opened folder and parent folders of open files.", "Disable automatic repository scanning.", "Scan for subfolders of the currently opened folder.", "Scan for parent folders of open files."}
@(private = "file")
PARENTS := [?]base.Js_Value{"always", "never", "prompt"}
@(private = "file")
PARENTS_TEXTS := [?]string{"Always open a repository in parent folders of workspaces or open files.", "Never open a repository in parent folders of workspaces or open files.", "Prompt before opening a repository the parent folders of workspaces or open files."}
@(private = "file")
SORTS := [?]base.Js_Value{"committerdate", "alphabetically"}
@(private = "file")
COUNTS := [?]base.Js_Value{"all", "tracked", "off"}
@(private = "file")
COUNTS_TEXTS := [?]string{"Count all changes.", "Count only tracked changes.", "Turn off counter."}
@(private = "file")
AFTER_CLONE := [?]base.Js_Value{"always", "alwaysNewWindow", "whenNoFolderOpen", "prompt"}
@(private = "file")
AFTER_CLONE_TEXTS := [?]string{"Always open in current window.", "Always open in a new window.", "Only open in current window when no folder is opened.", "Always prompt for action."}
@(private = "file")
AFTER_COMMIT := [?]base.Js_Value{"none", "push", "sync"}
@(private = "file")
AFTER_COMMIT_TEXTS := [?]string{"Don't run any command after a commit.", "Run 'git push' after a successful commit.", "Run 'git pull' and 'git push' after a successful commit."}
@(private = "file")
SAVES := [?]base.Js_Value{"always", "staged", "never"}
@(private = "file")
SAVES_TEXTS := [?]string{"Check for any unsaved files.", "Check only for unsaved staged files.", "Disable this check."}
@(private = "file")
SMART := [?]base.Js_Value{"all", "tracked"}
@(private = "file")
SMART_TEXTS := [?]string{"Automatically stage all changes.", "Automatically stage tracked changes only."}
@(private = "file")
UNTRACKED := [?]base.Js_Value{"mixed", "separate", "hidden"}
@(private = "file")
UNTRACKED_TEXTS := [?]string{"All changes, tracked and untracked, appear together and behave equally.", "Untracked changes appear separately in the Source Control view. They are also excluded from several actions.", "Untracked changes are hidden and excluded from several actions."}
@(private = "file")
PROTECTION := [?]base.Js_Value{"alwaysCommit", "alwaysCommitToNewBranch", "alwaysPrompt"}
@(private = "file")
PROTECTION_TEXTS := [?]string{"Always commit changes to the protected branch.", "Always commit changes to a new branch.", "Always prompt before changes are committed to a protected branch."}
@(private = "file")
VIEW_MODES := [?]base.Js_Value{"tree", "list"}
@(private = "file")
VIEW_SORTS := [?]base.Js_Value{"name", "path", "status"}
@(private = "file")
DECORATIONS := [?]base.Js_Value{"all", "gutter", "overview", "minimap", "none"}
@(private = "file")
DECORATIONS_TEXTS := [?]string{"Show the diff decorations in all available locations.", "Show the diff decorations only in the editor gutter.", "Show the diff decorations only in the overview ruler.", "Show the diff decorations only in the minimap.", "Do not show the diff decorations."}
@(private = "file")
TRIM := [?]base.Js_Value{"true", "false"}
@(private = "file")
SCM_COUNTS := [?]base.Js_Value{"all", "focused", "off"}
@(private = "file")
text_schema := base.Json_Schema{type = {.String}}

@(private = "file")
register_scm_settings :: proc() {
	flag, text, number, choice :: wb.setting_bool, wb.setting_string, wb.setting_number, wb.setting_enum
	folder := platform.Configuration_Scope.Resource
	// Programs and folders that a repository must not choose
	restricted :: proc(s: wb.Setting) -> wb.Setting {
		out := s
		out.schema.restricted = true
		return out
	}
	list :: proc(key, description: string, defaults: ..string) -> wb.Setting {
		array := base.js_array_create(wb.sh_heap())
		for d in defaults do append(&array.items, base.js_string(d, wb.sh_heap()))
		return {key, {type = {.Array}, items = &text_schema, description = description, default = array, scope = platform.Configuration_Scope.Resource}}
	}
	wb.register_settings("git", "Git", 20, {
		flag("git.enabled", "Whether Git is enabled.", true, folder),
		restricted(text("git.path", "Path and filename of the git executable. Empty: the one of the shell environment.", "", .Application)),
		choice("git.autoRepositoryDetection", "Configures when repositories should be automatically detected.", "true", DETECTION[:], DETECTION_TEXTS[:]),
		flag("git.autorefresh", "Whether auto refreshing is enabled.", true),
		choice("git.autofetch", "When set to true, commits will automatically be fetched from the default remote of the current Git repository. Setting to all will fetch from all remotes.", "false", AUTOFETCH[:], AUTOFETCH_TEXTS[:], folder),
		number("git.autofetchPeriod", "Duration in seconds between each automatic git fetch, when git.autofetch is enabled.", 180, 10, 86400, folder),
		text("git.branchPrefix", "Prefix used when creating a new branch.", "", folder),
		list("git.branchProtection", "List of protected branches. By default, a prompt is shown before changes are committed to a protected branch."),
		choice("git.branchProtectionPrompt", "Controls whether a prompt is being shown before changes are committed to a protected branch.", "alwaysPrompt", PROTECTION[:], PROTECTION_TEXTS[:], folder),
		text("git.branchWhitespaceChar", "The character to replace whitespace in new branch names.", "-"),
		choice("git.branchSortOrder", "Controls the sort order for branches.", "committerdate", SORTS[:]),
		list("git.checkoutType", "Controls what type of Git refs are listed when running Checkout to: local, remote, tags.", "local", "remote", "tags"),
		choice("git.countBadge", "Controls the Git count badge.", "all", COUNTS[:], COUNTS_TEXTS[:], folder),
		list("git.ignoredRepositories", "List of Git repositories to ignore."),
		list("git.scanRepositories", "List of paths to search for Git repositories in, inside of the opened folder."),
		list("git.repositoryScanIgnoredFolders", "List of folders that are ignored while scanning for Git repositories.", "node_modules"),
		number("git.repositoryScanMaxDepth", "Controls the depth used when scanning workspace folders for Git repositories. Can be set to -1 for no limit.", 1, -1, 100, folder),
		choice("git.openRepositoryInParentFolders", "Control whether a repository in parent folders of workspaces or open files should be opened.", "prompt", PARENTS[:], PARENTS_TEXTS[:], folder),
		flag("git.showProgress", "Controls whether Git actions should show progress.", true, folder),
		flag("git.confirmSync", "Confirm before synchronizing Git repositories.", true),
		flag("git.allowNoVerifyCommit", "Controls whether commits without running pre-commit and commit-msg hooks are allowed.", false),
		flag("git.confirmNoVerifyCommit", "Controls whether to ask for confirmation before committing without verification.", true),
		flag("git.confirmEmptyCommits", "Always confirm the creation of empty commits for the 'Git: Commit Empty' command.", true, folder),
		flag("git.decorations.enabled", "Controls whether Git contributes colors and badges to the Explorer and the Open Editors view.", true),
		flag("git.enableSmartCommit", "Commit all changes when there are no staged changes.", false, folder),
		flag("git.suggestSmartCommit", "Suggests to enable smart commit (commit all changes when there are no staged changes).", true, folder),
		choice("git.smartCommitChanges", "Control which changes are automatically staged by Smart Commit.", "all", SMART[:], SMART_TEXTS[:], folder),
		flag("git.enableCommitSigning", "Enables commit signing with GPG, X.509, or SSH.", false, folder),
		flag("git.alwaysSignOff", "Controls the signoff flag for all commits.", false, folder),
		choice("git.promptToSaveFilesBeforeCommit", "Controls whether Git should check for unsaved files before committing.", "always", SAVES[:], SAVES_TEXTS[:], folder),
		choice("git.promptToSaveFilesBeforeStash", "Controls whether Git should check for unsaved files before stashing changes.", "always", SAVES[:], SAVES_TEXTS[:], folder),
		choice("git.postCommitCommand", "Run a git command after a successful commit.", "none", AFTER_COMMIT[:], AFTER_COMMIT_TEXTS[:], folder),
		flag("git.requireGitUserConfig", "Controls whether to require explicit Git user configuration or allow Git to guess if missing.", true, folder),
		flag("git.useCommitInputAsStashMessage", "Controls whether to use the message from the commit input box as the default stash message.", false, folder),
		restricted(text("git.defaultCloneDirectory", "The default location to clone a Git repository.", "", .Application)),
		text("git.defaultBranchName", "The name of the default branch when initializing a new Git repository. When set to empty, the default branch name configured in Git will be used.", "main", folder),
		choice("git.openAfterClone", "Controls whether to open a repository automatically after cloning.", "prompt", AFTER_CLONE[:], AFTER_CLONE_TEXTS[:]),
		flag("git.showCommitInput", "Controls whether to show the commit input in the Git source control panel.", true, folder),
		flag("git.inputValidation", "Controls whether to show commit message input validation diagnostics.", true),
		number("git.inputValidationLength", "Controls the commit message length threshold for showing a warning.", 72, 0, 10000),
		number("git.inputValidationSubjectLength", "Controls the commit message subject length threshold for showing a warning. 0 uses the value of git.inputValidationLength.", 50, 0, 10000),
		flag("git.alwaysShowStagedChangesResourceGroup", "Always show the Staged Changes resource group.", false, folder),
		choice("git.untrackedChanges", "Controls how untracked changes behave.", "mixed", UNTRACKED[:], UNTRACKED_TEXTS[:], folder),
		flag("git.openDiffOnClick", "Controls whether the diff editor should be opened when clicking a change. Otherwise the regular editor will be opened.", true, folder),
		flag("git.showInlineOpenFileAction", "Controls whether to show an inline Open File action in the Git changes view.", true),
		flag("git.detectSubmodules", "Controls whether to automatically detect Git submodules.", true, folder),
		number("git.detectSubmodulesLimit", "Controls the limit of Git submodules detected.", 10, 0, 1000, folder),
		flag("git.detectWorktrees", "Controls whether to automatically detect Git worktrees inside of the opened folder.", false, folder),
		number("git.detectWorktreesLimit", "Controls the limit of Git worktrees detected.", 50, 0, 1000, folder),
		flag("git.ignoreSubmodules", "Ignore modifications to submodules in the file tree.", false, folder),
		number("git.similarityThreshold", "Controls the threshold of the similarity index for changes in a pair of added/deleted files to be considered a rename.", 50, 0, 100, folder),
		number("git.statusLimit", "Controls how to limit the number of changes that can be parsed from Git status command. Can be set to 0 for no limit.", 10000, 0, 1_000_000, folder),
		number("git.commitShortHashLength", "Controls the length of the commit short hash.", 7, 7, 40, folder),
		flag("git.fetchOnPull", "When enabled, fetch all branches when pulling. Otherwise, fetch just the current one.", false, folder),
		flag("git.pruneOnFetch", "Prune when fetching.", false, folder),
		flag("git.pullTags", "Fetch all tags when pulling.", true, folder),
		flag("git.pullBeforeCheckout", "Controls whether a branch that does not have outgoing commits is fast-forwarded before it is checked out.", false, folder),
		flag("git.autoStash", "Stash any changes before pulling and restore them after successful pull.", false, folder),
		flag("git.rebaseWhenSync", "Force Git to use rebase when running the sync command.", false, folder),
		flag("git.followTagsWhenSync", "Push all annotated tags when running the sync command.", false, folder),
		flag("git.allowForcePush", "Controls whether force push is enabled. It always runs with a lease and asks first.", false),
		flag("git.showPushSuccessNotification", "Controls whether to show a notification when a push is successful.", false),
		flag("git.enableStatusBarSync", "Controls whether the Git Sync command appears in the status bar.", true, folder),
		flag("git.blame.editorDecoration.enabled", "Controls whether to show blame information in the editor using editor decorations.", false),
		text("git.blame.editorDecoration.template", "Template for the blame information editor decoration: hash, hashShort, subject, authorName, authorEmail, authorDate, authorDateAgo.", "${subject}, ${authorName} (${authorDateAgo})"),
		flag("git.blame.statusBarItem.enabled", "Controls whether to show blame information in the status bar.", true),
		text("git.blame.statusBarItem.template", "Template for the blame information status bar item.", "${authorName} (${authorDateAgo})"),
		flag("git.blame.ignoreWhitespace", "Controls whether to ignore whitespace changes when computing blame information.", false),
	})
	wb.register_settings("scm", "Source Control", 19, {
		choice("scm.diffDecorations", "Controls diff decorations in the editor.", "all", DECORATIONS[:], DECORATIONS_TEXTS[:]),
		choice("scm.diffDecorationsIgnoreTrimWhitespace", "Controls whether leading and trailing whitespace is ignored in Source Control diff gutter decorations.", "false", TRIM[:]),
		choice("scm.countBadge", "Controls the count badge on the Source Control icon on the Activity Bar.", "all", SCM_COUNTS[:]),
		choice("scm.defaultViewMode", "Controls the default Source Control repository view mode.", "list", VIEW_MODES[:]),
		choice("scm.defaultViewSortKey", "Controls the default Source Control repository changes sort order when viewed as a list.", "path", VIEW_SORTS[:]),
		flag("scm.compactFolders", "Controls whether the Source Control view should render folders in a compact form.", true),
		number("scm.graph.pageSize", "The number of items to show in the Source Control Graph view by default and when loading more items.", 50, 1, 1000),
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Views

@(private = "file")
register_scm_views :: proc() {
	wb.register_view_container({
		id = CONTAINER, title = "Source Control", icon = base.CODICON_SOURCE_CONTROL, order = 2, location = .Side_Bar,
		open_command = wb.View_Open_Command{title = "Show Source Control", mnemonic_title = "Source &&Control", keybinding = {primary = CTRL | SHIFT | code(.Key_G)}},
	})
	several := platform.context_key_expr_greater("gitOpenRepositoryCount", 1)
	wb.register_view({id = REPOSITORIES_VIEW, container_id = CONTAINER, name = "Repositories", icon = base.CODICON_REPO, order = 0, weight = 15, when_ = several, create = repositories_view_create})
	wb.register_view({id = CHANGES_VIEW, container_id = CONTAINER, name = "Changes", icon = base.CODICON_SOURCE_CONTROL, order = 1, weight = 60, create = scm_view_create})
	wb.register_view({id = HISTORY_VIEW, container_id = CONTAINER, name = "Graph", icon = base.CODICON_GIT_COMMIT, order = 2, weight = 40, when_ = has("gitOpenRepositoryCount"), create = history_view_create})
	wb.register_view({id = FILE_HISTORY_VIEW, container_id = CONTAINER, name = "File History", icon = base.CODICON_HISTORY, order = 3, weight = 25, when_ = has("gitOpenRepositoryCount"), collapsed = true, create = file_history_view_create})

	welcome :: proc(content: string, when_: ^platform.Context_Key_Expression) {
		wb.register_view_welcome_content({view_id = CHANGES_VIEW, content = content, when_ = when_})
	}
	no_folder := is("workspaceFolderCount", "0")
	some_folder := platform.context_key_expr_not_equals("workspaceFolderCount", "0")
	none := not("gitOpenRepositoryCount")
	welcome("Git is turned off by the setting git.enabled.\n[Enable Git](command:git.enable)", is("git.state", "disabled"))
	welcome("Git only runs in folders that you trust, because the configuration of a repository can start programs.\n[Manage Workspace Trust](command:workbench.trust.manage)", is("git.state", "untrusted"))
	welcome("Install Git, a popular source control system, to track code changes and collaborate with others.\n[Open git-scm.com](https://git-scm.com/downloads/mac)\nIf it is installed, set its path in the setting git.path.\n[Try Again](command:git.restart)", is("git.state", "noGit"))
	welcome("The installed version of Git is too old. Version 2.11 or later is needed.\n[Open git-scm.com](https://git-scm.com/downloads/mac)\n[Try Again](command:git.restart)", is("git.state", "oldGit"))
	welcome("Looking for Git repositories...", both(is("git.state", "starting"), some_folder))
	welcome("In order to use Git features, you can open a folder containing a Git repository or clone from a URL.\n[Open Folder](command:workbench.action.files.openFolder)\n[Clone Repository](command:git.clone)", both(no_folder, platform.context_key_expr_not_equals("git.state", "untrusted"), platform.context_key_expr_not_equals("git.state", "noGit"), platform.context_key_expr_not_equals("git.state", "disabled"), platform.context_key_expr_not_equals("git.state", "oldGit")))
	welcome("The folder currently open doesn't have a Git repository. You can initialize a repository which will enable source control features powered by Git.\n[Initialize Repository](command:git.init)\nA repository in a folder above can be opened too.\n[Open Repositories in Parent Folders](command:git.openRepositoriesInParentFolders)", both(is("git.state", "ready"), none, some_folder))
	wb.register_view_welcome_content({view_id = HISTORY_VIEW, content = "There are no commits yet."})
	wb.register_view_welcome_content({view_id = FILE_HISTORY_VIEW, content = "The active editor has no file with commits."})
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

// `r` is nil only for commands without `needs_repository`.
@(private = "file")
Run :: #type proc(s: ^Scm, r: ^Repository, args: []any)

@(private = "file")
Command_Options :: struct {
	anywhere: bool, // works without a repository
	category: string, // "" = "Git"
	hidden:   bool, // not in the command palette
	icon:     string,
	when_:    ^platform.Context_Key_Expression, // when it is enabled
	toggled:  ^platform.Context_Key_Expression,
	key:      u32,
	second:   u32,
	key_when: ^platform.Context_Key_Expression,
	menu:     platform.Menu_Id, // one of the menus below, with `group` and `order`
	group:    string,
	order:    f64,
	short:    string, // the title in the menu
	menus:    []platform.Action2_Menu,
}

@(private = "file")
command :: proc(id, title: string, run: Run, o := Command_Options{}) {
	Entry :: struct {
		run:      Run,
		anywhere: bool,
	}
	entry := new_clone(Entry{run, o.anywhere}, wb.sh_heap())
	rules: [1]platform.Keybinding_Rule
	if o.key != 0 {
		rules[0].primary, rules[0].when_ = o.key, o.key_when
		if o.second != 0 do rules[0].primary = base.key_chord(o.key, o.second)
	}
	icon: base.Theme_Icon
	if o.icon != "" do icon.id = o.icon
	enabled := o.when_
	if !o.anywhere {
		ready := has("gitOpenRepositoryCount")
		enabled = both(ready, o.when_) if o.when_ != nil else ready
	}
	wb.register_command({
		id = id, title = title, category = o.category if o.category != "" else "Git", icon = icon, palette = !o.hidden,
		precondition = enabled, toggled = o.toggled, menus = o.menus, keybindings = rules[:1 if o.key != 0 else 0], requires_trust = !o.anywhere, data = entry,
		run = proc(data: rawptr, w: ^wb.Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
			e := cast(^Entry)data
			s := scm_of(w)
			if s == nil do return nil
			r := repository_of(s, args)
			if r == nil && !e.anywhere {
				scm_notify(s, .Info, "There are no open Git repositories.")
				return nil
			}
			e.run(s, r, args)
			return nil
		},
	})
	if string(o.menu) != "" do wb.register_menu_item(o.menu, id, o.short if o.short != "" else title, o.group, o.order)
}

// The repository of the first argument (its root, or a path or uri inside of it), or the one of the view.
@(private = "file")
repository_of :: proc(s: ^Scm, args: []any) -> ^Repository {
	if path := path_argument(args); path != "" {
		if r := scm_find(s, path); r != nil do return r
		if r := scm_repository_of_path(s, path); r != nil do return r
	}
	return s.selected
}

@(private = "file")
path_argument :: proc(args: []any) -> string {
	text := wb.sh_arg_string(args, 0)
	if text == "" || base.path_is_absolute(text) do return text
	if uri := base.uri_parse(text, allocator = context.temp_allocator); uri.scheme == "file" do return base.uri_fs_path(uri, context.temp_allocator)
	return ""
}

@(private = "file")
COMMIT_MENU := platform.Menu_Id("git.commit")
@(private = "file")
CHANGES_MENU := platform.Menu_Id("git.changes")
@(private = "file")
BRANCH_MENU := platform.Menu_Id("git.branch")
@(private = "file")
REMOTE_MENU := platform.Menu_Id("git.remotes")
@(private = "file")
PULL_PUSH_MENU := platform.Menu_Id("git.pullpush")
@(private = "file")
STASH_MENU := platform.Menu_Id("git.stash")
@(private = "file")
TAGS_MENU := platform.Menu_Id("git.tags")
@(private = "file")
WORKTREE_MENU := platform.Menu_Id("git.worktrees")

// The change of the active file, or of a path given to the command; false when git sees none.
@(private = "file")
changes_of_file :: proc(s: ^Scm, r: ^Repository, args: []any, groups: bit_set[Group]) -> []Change {
	path := path_argument(args)
	if path == "" do path = active_file(s.w)
	if path == "" || r.status == nil do return nil
	relative, ok := repository_relative(r, path)
	if !ok do return nil
	list := make([dynamic]Change, context.temp_allocator)
	for group in groups do for c in r.status.changes[group] do if relative == "" || c.path == relative || strings.has_prefix(c.path, strings.concatenate({relative, "/"}, context.temp_allocator)) do append(&list, c)
	return list[:]
}

@(private = "file")
all_changes :: proc(r: ^Repository, groups: bit_set[Group]) -> []Change {
	list := make([dynamic]Change, context.temp_allocator)
	if r.status != nil do for group in groups do append(&list, ..r.status.changes[group])
	return list[:]
}

// The repository of the active file when no other is named.
@(private = "file")
of_file :: proc(s: ^Scm, r: ^Repository, args: []any) -> ^Repository {
	if path_argument(args) != "" do return r
	if found := scm_repository_of_path(s, active_file(s.w)); found != nil do return found
	return r
}

@(private = "file")
register_change_commands :: proc() {
	head := has("gitHasHead")
	command("git.commit", "Commit", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {})}, {
		icon = "check", menu = COMMIT_MENU, group = "1_commit", order = 1,
		menus = {{id = platform.MENU_VIEW_TITLE, group = "navigation", order = 1, when_ = both(is("view", CHANGES_VIEW), has("gitOpenRepositoryCount"))}},
	})
	command("git.commitStaged", "Commit Staged", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {staged_only = true})}, {menu = COMMIT_MENU, group = "1_commit", order = 2})
	command("git.commitAll", "Commit All", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {all = true})}, {menu = COMMIT_MENU, group = "1_commit", order = 3})
	command("git.commitAmend", "Commit (Amend)", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {amend = true})}, {when_ = head, menu = COMMIT_MENU, group = "2_amend", order = 1})
	command("git.commitAllAmend", "Commit All (Amend)", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {all = true, amend = true})}, {when_ = head, menu = COMMIT_MENU, group = "2_amend", order = 2})
	command("git.undoCommit", "Undo Last Commit", proc(s: ^Scm, r: ^Repository, _: []any) {undo_last_commit(s, r)}, {when_ = head, menu = COMMIT_MENU, group = "2_amend", order = 3})
	command("git.commitSigned", "Commit (Signed Off)", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {sign_off = true})}, {menu = COMMIT_MENU, group = "3_signoff", order = 1})
	command("git.commitAllSigned", "Commit All (Signed Off)", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {all = true, sign_off = true})}, {menu = COMMIT_MENU, group = "3_signoff", order = 2})
	command("git.commitEmpty", "Commit Empty", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {empty = true})})
	command("git.commitNoVerify", "Commit (No Verify)", proc(s: ^Scm, r: ^Repository, _: []any) {commit(s, r, {no_verify = true})}, {when_ = has("config.git.allowNoVerifyCommit")})
	command("git.commitMessageAccept", "Focus on Commit Message", proc(s: ^Scm, _: ^Repository, _: []any) {
		wb.views_open_view(s.w, CHANGES_VIEW, true)
		if s.view != nil do scm_view_focus_input(s.view)
	})
	command("git.continue", "Continue Merge, Rebase or Cherry-Pick", proc(s: ^Scm, r: ^Repository, _: []any) {operation_continue(s, r)}, {when_ = platform.context_key_expr_not_equals("gitOperation", ""), menu = COMMIT_MENU, group = "4_operation", order = 1})
	command("git.skip", "Skip Commit of Rebase or Cherry-Pick...", proc(s: ^Scm, r: ^Repository, _: []any) {operation_skip(s, r)}, {when_ = both(platform.context_key_expr_not_equals("gitOperation", ""), platform.context_key_expr_not_equals("gitOperation", "merge")), menu = COMMIT_MENU, group = "4_operation", order = 2})
	command("git.mergeAbort", "Abort Merge, Rebase or Cherry-Pick...", proc(s: ^Scm, r: ^Repository, _: []any) {operation_abort(s, r)}, {when_ = platform.context_key_expr_not_equals("gitOperation", ""), menu = COMMIT_MENU, group = "4_operation", order = 3})

	command("git.stage", "Stage Changes of File", proc(s: ^Scm, r: ^Repository, args: []any) {
		owner := of_file(s, r, args)
		if list := changes_of_file(s, owner, args, {.Working_Tree, .Untracked, .Merge}); len(list) > 0 do stage_changes(s, owner, list)
	})
	command("git.stageAll", "Stage All Changes", proc(s: ^Scm, r: ^Repository, _: []any) {
		groups := bit_set[Group]{.Working_Tree}
		if wb.sh_string(s.w, "git.untrackedChanges", "mixed") == "mixed" do groups += {.Untracked}
		if list := all_changes(r, groups); len(list) > 0 do stage_changes(s, r, list)
	}, {menu = CHANGES_MENU, group = "changes", order = 1})
	command("git.stageAllMerge", "Stage All Merge Changes", proc(s: ^Scm, r: ^Repository, _: []any) {if list := all_changes(r, {.Merge}); len(list) > 0 do stage_changes(s, r, list)})
	command("git.stageAllUntracked", "Stage All Untracked Changes", proc(s: ^Scm, r: ^Repository, _: []any) {if list := all_changes(r, {.Untracked}); len(list) > 0 do stage_changes(s, r, list)})
	command("git.unstage", "Unstage Changes of File", proc(s: ^Scm, r: ^Repository, args: []any) {
		owner := of_file(s, r, args)
		if list := changes_of_file(s, owner, args, {.Index}); len(list) > 0 do unstage_paths(s, owner, change_paths(list))
	})
	command("git.unstageAll", "Unstage All Changes", proc(s: ^Scm, r: ^Repository, _: []any) {unstage_paths(s, r, nil)}, {menu = CHANGES_MENU, group = "changes", order = 2})
	command("git.clean", "Discard Changes of File...", proc(s: ^Scm, r: ^Repository, args: []any) {
		owner := of_file(s, r, args)
		if list := changes_of_file(s, owner, args, {.Working_Tree, .Untracked}); len(list) > 0 do discard_changes(s, owner, list)
	})
	command("git.cleanAll", "Discard All Changes...", proc(s: ^Scm, r: ^Repository, _: []any) {
		groups := bit_set[Group]{.Working_Tree}
		if wb.sh_string(s.w, "git.untrackedChanges", "mixed") == "mixed" do groups += {.Untracked}
		if list := all_changes(r, groups); len(list) > 0 do discard_changes(s, r, list)
	}, {menu = CHANGES_MENU, group = "changes", order = 3})
	command("git.cleanAllUntracked", "Discard All Untracked Changes...", proc(s: ^Scm, r: ^Repository, _: []any) {if list := all_changes(r, {.Untracked}); len(list) > 0 do discard_changes(s, r, list)})
	command("git.ignore", "Add to .gitignore", proc(s: ^Scm, r: ^Repository, args: []any) {
		owner := of_file(s, r, args)
		if list := changes_of_file(s, owner, args, {.Untracked}); len(list) > 0 do ignore_paths(s, owner, change_paths(list))
	})

	any_stash := has("gitHasStash")
	command("git.stash", "Stash", proc(s: ^Scm, r: ^Repository, _: []any) {stash_push(s, r, .Tracked)}, {menu = STASH_MENU, group = "1_push", order = 1})
	command("git.stashIncludeUntracked", "Stash (Include Untracked)", proc(s: ^Scm, r: ^Repository, _: []any) {stash_push(s, r, .Untracked)}, {menu = STASH_MENU, group = "1_push", order = 2})
	command("git.stashStaged", "Stash Staged", proc(s: ^Scm, r: ^Repository, _: []any) {stash_push(s, r, .Staged)}, {menu = STASH_MENU, group = "1_push", order = 3})
	command("git.stashApplyLatest", "Apply Latest Stash", proc(s: ^Scm, r: ^Repository, _: []any) {stash_do(s, r, .Apply, latest = true)}, {when_ = any_stash, menu = STASH_MENU, group = "2_apply", order = 1})
	command("git.stashApply", "Apply Stash...", proc(s: ^Scm, r: ^Repository, _: []any) {stash_do(s, r, .Apply)}, {when_ = any_stash, menu = STASH_MENU, group = "2_apply", order = 2})
	command("git.stashPopLatest", "Pop Latest Stash", proc(s: ^Scm, r: ^Repository, _: []any) {stash_do(s, r, .Pop, latest = true)}, {when_ = any_stash, menu = STASH_MENU, group = "3_pop", order = 1})
	command("git.stashPop", "Pop Stash...", proc(s: ^Scm, r: ^Repository, _: []any) {stash_do(s, r, .Pop)}, {when_ = any_stash, menu = STASH_MENU, group = "3_pop", order = 2})
	command("git.stashDrop", "Drop Stash...", proc(s: ^Scm, r: ^Repository, _: []any) {stash_do(s, r, .Drop)}, {when_ = any_stash, menu = STASH_MENU, group = "4_drop", order = 1})
	command("git.stashDropAll", "Drop All Stashes...", proc(s: ^Scm, r: ^Repository, _: []any) {stash_do(s, r, .Drop_All)}, {when_ = any_stash, menu = STASH_MENU, group = "4_drop", order = 2})
	command("git.stashView", "View Stash...", proc(s: ^Scm, r: ^Repository, _: []any) {stash_do(s, r, .View)}, {when_ = any_stash, menu = STASH_MENU, group = "5_view", order = 1})
}

@(private = "file")
register_branch_commands :: proc() {
	head := has("gitHasHead")
	command("git.checkout", "Checkout to...", proc(s: ^Scm, r: ^Repository, _: []any) {checkout_pick(s, r)}, {menu = BRANCH_MENU, group = "1_checkout", order = 1})
	command("git.checkoutDetached", "Checkout to (Detached)...", proc(s: ^Scm, r: ^Repository, _: []any) {checkout_pick(s, r, true)}, {menu = BRANCH_MENU, group = "1_checkout", order = 2})
	command("git.branch", "Create Branch...", proc(s: ^Scm, r: ^Repository, _: []any) {create_branch(s, r)}, {menu = BRANCH_MENU, group = "2_create", order = 1})
	command("git.branchFrom", "Create Branch From...", proc(s: ^Scm, r: ^Repository, _: []any) {create_branch(s, r, pick = true)}, {menu = BRANCH_MENU, group = "2_create", order = 2})
	command("git.merge", "Merge...", proc(s: ^Scm, r: ^Repository, _: []any) {join(s, r, .Merge)}, {when_ = head, menu = BRANCH_MENU, group = "3_merge", order = 1})
	command("git.mergeSquash", "Merge (Squash)...", proc(s: ^Scm, r: ^Repository, _: []any) {join(s, r, .Squash)}, {when_ = head, menu = BRANCH_MENU, group = "3_merge", order = 2})
	command("git.rebase", "Rebase Branch...", proc(s: ^Scm, r: ^Repository, _: []any) {join(s, r, .Rebase)}, {when_ = head, menu = BRANCH_MENU, group = "3_merge", order = 3})
	command("git.cherryPick", "Cherry Pick...", proc(s: ^Scm, r: ^Repository, _: []any) {join(s, r, .Cherry_Pick)}, {when_ = head})
	command("git.renameBranch", "Rename Branch...", proc(s: ^Scm, r: ^Repository, _: []any) {rename_branch(s, r)}, {when_ = head, menu = BRANCH_MENU, group = "4_edit", order = 1})
	command("git.deleteBranch", "Delete Branch...", proc(s: ^Scm, r: ^Repository, _: []any) {delete_branch(s, r)}, {menu = BRANCH_MENU, group = "4_edit", order = 2})
	command("git.deleteRemoteBranch", "Delete Remote Branch...", proc(s: ^Scm, r: ^Repository, _: []any) {delete_remote_branch(s, r)}, {when_ = has("gitHasRemotes"), menu = BRANCH_MENU, group = "4_edit", order = 3})
	command("git.publish", "Publish Branch...", proc(s: ^Scm, r: ^Repository, _: []any) {publish_branch(s, r)}, {when_ = head, menu = BRANCH_MENU, group = "5_publish", order = 1})
	command("git.createTag", "Create Tag...", proc(s: ^Scm, r: ^Repository, _: []any) {create_tag(s, r)}, {when_ = head, menu = TAGS_MENU, group = "tags", order = 1})
	command("git.deleteTag", "Delete Tag...", proc(s: ^Scm, r: ^Repository, _: []any) {delete_tag(s, r)}, {menu = TAGS_MENU, group = "tags", order = 2})
	command("git.deleteRemoteTag", "Delete Remote Tag...", proc(s: ^Scm, r: ^Repository, _: []any) {delete_tag(s, r, true)}, {when_ = has("gitHasRemotes"), menu = TAGS_MENU, group = "tags", order = 3})
	command("git.pushTags", "Push Tags", proc(s: ^Scm, r: ^Repository, _: []any) {push_tags(s, r)}, {when_ = has("gitHasRemotes"), menu = TAGS_MENU, group = "tags", order = 4})
	command("git.createWorktree", "Create Worktree...", proc(s: ^Scm, r: ^Repository, _: []any) {add_worktree(s, r)}, {menu = WORKTREE_MENU, group = "worktrees", order = 1})
	command("git.openWorktree", "Open Worktree...", proc(s: ^Scm, r: ^Repository, _: []any) {worktree_do(s, r, false)}, {menu = WORKTREE_MENU, group = "worktrees", order = 2})
	command("git.deleteWorktree", "Delete Worktree...", proc(s: ^Scm, r: ^Repository, _: []any) {worktree_do(s, r, true)}, {menu = WORKTREE_MENU, group = "worktrees", order = 3})
	command("git.updateSubmodules", "Update Submodules", proc(s: ^Scm, r: ^Repository, _: []any) {update_submodules(s, r)})
}

@(private = "file")
register_remote_commands :: proc() {
	remotes := has("gitHasRemotes")
	command("git.sync", "Sync", proc(s: ^Scm, r: ^Repository, _: []any) {sync_changes(s, r)}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "1_sync", order = 1})
	command("git.pull", "Pull", proc(s: ^Scm, r: ^Repository, _: []any) {pull(s, r)}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "2_pull", order = 1})
	command("git.pullRebase", "Pull (Rebase)", proc(s: ^Scm, r: ^Repository, _: []any) {pull(s, r, .Rebase)}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "2_pull", order = 2})
	command("git.pullFrom", "Pull from...", proc(s: ^Scm, r: ^Repository, _: []any) {pull(s, r, .From)}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "2_pull", order = 3})
	command("git.push", "Push", proc(s: ^Scm, r: ^Repository, _: []any) {push_action(s, r)}, {menu = PULL_PUSH_MENU, group = "3_push", order = 1})
	command("git.pushTo", "Push to...", proc(s: ^Scm, r: ^Repository, _: []any) {push_action(s, r, {to = true})}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "3_push", order = 2})
	command("git.pushForce", "Push (Force With Lease)...", proc(s: ^Scm, r: ^Repository, _: []any) {push_action(s, r, {force = true})}, {when_ = both(remotes, has("config.git.allowForcePush"))})
	command("git.fetch", "Fetch", proc(s: ^Scm, r: ^Repository, _: []any) {fetch(s, r)}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "4_fetch", order = 1})
	command("git.fetchPrune", "Fetch (Prune)", proc(s: ^Scm, r: ^Repository, _: []any) {fetch(s, r, .Prune)}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "4_fetch", order = 2})
	command("git.fetchAll", "Fetch From All Remotes", proc(s: ^Scm, r: ^Repository, _: []any) {fetch(s, r, .All)}, {when_ = remotes, menu = PULL_PUSH_MENU, group = "4_fetch", order = 3})
	command("git.addRemote", "Add Remote...", proc(s: ^Scm, r: ^Repository, _: []any) {add_remote(s, r)}, {menu = REMOTE_MENU, group = "remotes", order = 1})
	command("git.removeRemote", "Remove Remote...", proc(s: ^Scm, r: ^Repository, _: []any) {remove_remote(s, r)}, {when_ = remotes, menu = REMOTE_MENU, group = "remotes", order = 2})
	command("git.cancelOperation", "Cancel Running Command", proc(s: ^Scm, r: ^Repository, _: []any) {cancel_running(s, r)})
	// The address of an argument could come from a link: then the user still chooses the folder
	command("git.clone", "Clone", proc(s: ^Scm, _: ^Repository, args: []any) {clone(s, wb.sh_arg_string(args, 0))}, {anywhere = true})
	command("git.cloneRecursive", "Clone (Recursive)", proc(s: ^Scm, _: ^Repository, args: []any) {clone(s, wb.sh_arg_string(args, 0), true)}, {anywhere = true})
	command("git.init", "Initialize Repository", proc(s: ^Scm, _: ^Repository, _: []any) {init_repository(s)}, {anywhere = true})
}

@(private = "file")
register_view_commands :: proc() {
	title := platform.MENU_VIEW_TITLE
	in_changes := both(is("view", CHANGES_VIEW), has("gitOpenRepositoryCount"))
	in_graph := is("view", HISTORY_VIEW)
	in_file := is("view", FILE_HISTORY_VIEW)
	command("git.refresh", "Refresh", proc(_: ^Scm, r: ^Repository, _: []any) {repository_refresh(r)}, {
		icon = "refresh", menus = {{id = title, group = "navigation", order = 2, when_ = in_changes}},
	})
	command("workbench.scm.action.setTreeViewMode", "View as Tree", proc(s: ^Scm, _: ^Repository, _: []any) {scm_view_set_as_tree(s, true)}, {
		category = "Source Control", menus = {{id = title, group = "8_view", order = 1, when_ = in_changes}},
	})
	command("workbench.scm.action.setListViewMode", "View as List", proc(s: ^Scm, _: ^Repository, _: []any) {scm_view_set_as_tree(s, false)}, {
		category = "Source Control", menus = {{id = title, group = "8_view", order = 2, when_ = in_changes}},
	})
	command("workbench.scm.action.collapseAll", "Collapse All", proc(s: ^Scm, _: ^Repository, _: []any) {scm_view_collapse_all(s)}, {
		category = "Source Control", menus = {{id = title, group = "8_view", order = 3, when_ = in_changes}},
	})
	command("git.viewChanges", "View Changes", proc(s: ^Scm, r: ^Repository, _: []any) {review_open(s, r, .Working_Tree)}, {menu = CHANGES_MENU, group = "view", order = 1, short = "Open Changes"})
	command("git.viewStagedChanges", "View Staged Changes", proc(s: ^Scm, r: ^Repository, _: []any) {review_open(s, r, .Index)}, {menu = CHANGES_MENU, group = "view", order = 2, short = "Open Staged Changes"})

	submenus := [?]struct {
		id:    platform.Menu_Id,
		title: string,
	}{{COMMIT_MENU, "Commit"}, {CHANGES_MENU, "Changes"}, {PULL_PUSH_MENU, "Pull, Push"}, {BRANCH_MENU, "Branch"}, {REMOTE_MENU, "Remote"}, {STASH_MENU, "Stash"}, {TAGS_MENU, "Tags"}, {WORKTREE_MENU, "Worktrees"}}
	for sub, i in submenus do wb.register_submenu(title, sub.id, sub.title, "2_main", f64(i), when_ = in_changes)
	wb.register_menu_item(title, "git.pull", "Pull", "1_header", 1, in_changes)
	wb.register_menu_item(title, "git.push", "Push", "1_header", 2, in_changes)
	wb.register_menu_item(title, "git.clone", "Clone", "1_header", 3, in_changes)
	wb.register_menu_item(title, "git.checkout", "Checkout to...", "1_header", 4, in_changes)
	wb.register_menu_item(title, "git.fetch", "Fetch", "1_header", 5, in_changes)

	command("workbench.scm.graph.refresh", "Refresh", proc(s: ^Scm, _: ^Repository, _: []any) {history_refresh(s)}, {
		category = "Source Control", hidden = true, icon = "refresh",
		menus = {{id = title, group = "navigation", order = 2, when_ = in_graph}, {id = title, group = "navigation", order = 2, when_ = in_file}},
	})
	command("workbench.scm.graph.allBranches", "Show All Branches", proc(s: ^Scm, _: ^Repository, _: []any) {history_set_all(s, true)}, {
		category = "Source Control", menus = {{id = title, group = "1_refs", order = 1, when_ = in_graph}},
	})
	command("workbench.scm.graph.currentBranch", "Show Current Branch", proc(s: ^Scm, _: ^Repository, _: []any) {history_set_all(s, false)}, {
		category = "Source Control", menus = {{id = title, group = "1_refs", order = 2, when_ = in_graph}},
	})
	wb.register_menu_item(title, "git.fetchAll", "Fetch From All Remotes", "2_remote", 1, in_graph)
	command("git.fileHistory.followEditor", "Follow the Active Editor", proc(s: ^Scm, _: ^Repository, _: []any) {file_history_show(s, "")}, {
		hidden = true, menus = {{id = title, group = "1_file", order = 1, when_ = in_file}},
	})

	command("git.close", "Close Repository", proc(s: ^Scm, r: ^Repository, _: []any) {scm_close_repository(s, r)})
	command("git.reopenClosedRepositories", "Reopen Closed Repositories...", proc(s: ^Scm, _: ^Repository, _: []any) {scm_reopen_closed(s)}, {anywhere = true})
	command("git.openRepositoriesInParentFolders", "Open Repositories in Parent Folders...", proc(s: ^Scm, _: ^Repository, _: []any) {scm_open_parents(s.w.id, false)}, {anywhere = true})
	command("git.restart", "Look for Git and Repositories Again", proc(s: ^Scm, _: ^Repository, _: []any) {scm_restart(s)}, {anywhere = true})
	command("git.enable", "Enable Git", proc(s: ^Scm, _: ^Repository, _: []any) {setting_write(s.w, "git.enabled", true)}, {anywhere = true, hidden = true})
}

// The quick diff of the active editor, or nil.
@(private = "file")
active_quick_diff :: proc(s: ^Scm) -> ^Quick_Diff {
	editor := s.w.editors.active_code_editor(s.w.editors.data)
	q := quick_diff_of(s, editor) if editor != nil else nil
	return q if q != nil && q.repo != nil else nil
}

@(private = "file")
step :: proc(s: ^Scm, delta: int, with_peek: bool) {
	q := active_quick_diff(s)
	if q == nil do return
	index := -1
	if q.peek != nil do index = (q.peek.index + delta + len(q.changes)) %% max(len(q.changes), 1)
	else if p, ok := eb.code_editor_get_position(q.editor).?; ok do index = next_change(q, p.line_number, delta)
	if index < 0 || index >= len(q.changes) do return
	line := max(q.changes[index].new_start, 1)
	if with_peek {
		quick_peek_show(q, index)
		return
	}
	eb.code_editor_set_position(q.editor, {line, 1})
	eb.code_editor_reveal_line_in_center_if_outside_viewport(q.editor, line)
}

@(private = "file")
register_editor_commands :: proc() {
	in_text := both(has("editorTextFocus"), is("resourceScheme", "file"))
	command("git.stageSelectedRanges", "Stage Selected Ranges", proc(s: ^Scm, _: ^Repository, _: []any) {
		if p := review_active(s); p != nil {
			review_do(p, "stage-lines")
			return
		}
		q := active_quick_diff(s)
		if q == nil do return
		ranges, _ := quick_diff_selected(q)
		quick_diff_stage(q, ranges)
	}, {
		key = CMD | code(.Key_K), second = CMD | ALT | code(.Key_S), key_when = in_text,
		menus = {{id = platform.MENU_EDITOR_CONTEXT, group = "2_git", order = 1, when_ = both(has("quickDiffDecorationCount"), is("resourceScheme", "file"))}},
	})
	command("git.unstageSelectedRanges", "Unstage Selected Ranges", proc(s: ^Scm, _: ^Repository, _: []any) {
		if p := review_active(s); p != nil do review_do(p, "unstage-lines")
	}, {key = CMD | code(.Key_K), second = CMD | code(.Key_N), key_when = is("activeEditor", REVIEW_INPUT_ID)})
	command("git.revertSelectedRanges", "Revert Selected Ranges...", proc(s: ^Scm, _: ^Repository, _: []any) {
		if p := review_active(s); p != nil {
			review_do(p, "discard-lines")
			return
		}
		q := active_quick_diff(s)
		if q == nil do return
		_, indices := quick_diff_selected(q)
		quick_diff_revert(q, indices)
	}, {
		key = CMD | code(.Key_K), second = CMD | code(.Key_R), key_when = in_text,
		menus = {{id = platform.MENU_EDITOR_CONTEXT, group = "2_git", order = 2, when_ = both(has("quickDiffDecorationCount"), is("resourceScheme", "file"))}},
	})
	count := has("quickDiffDecorationCount")
	command("editor.action.dirtydiff.next", "Show Next Change", proc(s: ^Scm, _: ^Repository, _: []any) {step(s, 1, true)}, {category = "Source Control", key = ALT | code(.F3), key_when = both(has("editorTextFocus"), count)})
	command("editor.action.dirtydiff.previous", "Show Previous Change", proc(s: ^Scm, _: ^Repository, _: []any) {step(s, -1, true)}, {category = "Source Control", key = SHIFT | ALT | code(.F3), key_when = both(has("editorTextFocus"), count)})
	command("workbench.action.editor.nextChange", "Go to Next Change", proc(s: ^Scm, _: ^Repository, _: []any) {step(s, 1, false)}, {category = "Source Control", key = ALT | code(.F5), key_when = both(has("editorTextFocus"), count)})
	command("workbench.action.editor.previousChange", "Go to Previous Change", proc(s: ^Scm, _: ^Repository, _: []any) {step(s, -1, false)}, {category = "Source Control", key = SHIFT | ALT | code(.F5), key_when = both(has("editorTextFocus"), count)})
	command("closeDirtyDiff", "Close Change", proc(s: ^Scm, _: ^Repository, _: []any) {
		q := active_quick_diff(s)
		if q == nil do return
		quick_peek_close(q)
		eb.code_editor_focus(q.editor)
	}, {hidden = true, anywhere = true, key = code(.Escape), key_when = has("dirtyDiffVisible")})

	command("git.openChange", "Open Changes", proc(s: ^Scm, r: ^Repository, args: []any) {
		owner := of_file(s, r, args)
		list := changes_of_file(s, owner, args, {.Merge, .Working_Tree, .Untracked, .Index})
		if len(list) == 0 {
			scm_notify(s, .Info, "The active file has no changes.")
			return
		}
		open_change(s, owner, list[0], true)
	}, {menus = {{id = platform.MENU_EDITOR_TITLE, group = "2_git", order = 1, when_ = both(is("resourceScheme", "file"), has("gitOpenRepositoryCount"))}}})
	command("git.openFile", "Open File", proc(s: ^Scm, _: ^Repository, args: []any) {
		path := path_argument(args)
		if path == "" do path = active_file(s.w)
		if path != "" do open_file(s.w, path)
	}, {menus = {{id = platform.MENU_EDITOR_TITLE, group = "2_git", order = 1, when_ = is("resourceScheme", GIT_SCHEME)}}})
	command("git.openHEADFile", "Open File (HEAD)", proc(s: ^Scm, r: ^Repository, args: []any) {
		path := path_argument(args)
		if path == "" do path = active_file(s.w)
		if path == "" do return
		p := s.w.editors.open(s.w.editors.data, {resource = git_uri(path, "HEAD"), options = {pinned = true}}, .Active_Group)
		base.promise_release(p)
	})
	command("git.viewFileHistory", "View File History", proc(s: ^Scm, _: ^Repository, args: []any) {
		path := path_argument(args)
		file_history_show(s, path if path != "" else active_file(s.w))
	}, {menus = {
		{id = platform.MENU_EXPLORER_CONTEXT, group = "4_timeline", order = 1, when_ = both(has("gitOpenRepositoryCount"), not("explorerResourceIsFolder"))},
		{id = platform.MENU_EDITOR_TITLE, group = "2_git", order = 2, when_ = both(is("resourceScheme", "file"), has("gitOpenRepositoryCount"))},
	}})
	command("git.acceptAllCurrent", "Accept All Current", proc(s: ^Scm, _: ^Repository, _: []any) {merge_accept_all(s, .Current)}, {category = "Merge Conflict", when_ = is("activeEditor", MERGE_INPUT_ID)})
	command("git.acceptAllIncoming", "Accept All Incoming", proc(s: ^Scm, _: ^Repository, _: []any) {merge_accept_all(s, .Incoming)}, {category = "Merge Conflict", when_ = is("activeEditor", MERGE_INPUT_ID)})
	command("git.acceptAllBoth", "Accept All Both", proc(s: ^Scm, _: ^Repository, _: []any) {merge_accept_all(s, .Both)}, {category = "Merge Conflict", when_ = is("activeEditor", MERGE_INPUT_ID)})
	command("git.openMergeEditor", "Resolve in Merge Editor", proc(s: ^Scm, r: ^Repository, args: []any) {
		owner := of_file(s, r, args)
		list := changes_of_file(s, owner, args, {.Merge})
		if len(list) > 0 do open_change(s, owner, list[0], true)
		else do scm_notify(s, .Info, "The active file has no conflicts.")
	})

	command("git.blame.toggleFile", "Toggle Blame of the Whole File", proc(s: ^Scm, _: ^Repository, _: []any) {blame_toggle_file(s)})
	command("git.blame.toggleEditorDecoration", "Toggle Blame Editor Decoration", proc(s: ^Scm, _: ^Repository, _: []any) {
		setting_write(s.w, "git.blame.editorDecoration.enabled", !wb.sh_bool(s.w, "git.blame.editorDecoration.enabled"))
	})
	command("git.blame.toggleStatusBarItem", "Toggle Blame Status Bar Item", proc(s: ^Scm, _: ^Repository, _: []any) {
		setting_write(s.w, "git.blame.statusBarItem.enabled", !wb.sh_bool(s.w, "git.blame.statusBarItem.enabled", true))
	})
	command("git.blameStatusBarItem.viewCommit", "View the Commit of the Current Line", proc(s: ^Scm, _: ^Repository, _: []any) {blame_view_commit(s)})
}
