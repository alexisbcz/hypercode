# Gaps: `src/wb_extensions`

- Data only: themes, icon themes, snippets, languages with their configuration, keybindings, settings and defaults. `commands`, `menus`,
  `views`, `walkthroughs`, `productIconThemes`, `semanticTokenScopes`, `jsonValidation` and the rest are listed on the Features page, and not used
  here. TextMate grammars are never used; the page says so.
- Keybindings: a rule that removes one (`-command`) is ignored, as is one for a command that neither Hypercode nor the host knows.
- `configurationDefaults` cannot change settings of the application or those that need a trusted folder. Stricter than VS Code on purpose.
- Pictures: SVG is not shown (icons fall back to a symbol, badges in a README to their text). A README shows the pictures of the installed package;
  those from the network need `markdown.preview.remoteImages` and a trusted folder. Before the installation there are only the remote ones.
- Not there: changelog, reviews, installing a given version, extension profiles, enabling for one workspace, automatic updates, workspace
  recommendations (`.vscode/extensions.json`), recommended extensions other than a fixed text, dragging a .vsix onto the view.
- The folder is read at the start and after own changes. What another process changes there shows after a restart.
- An extension that is not installed shows no descriptions for texts that are in its `package.nls.json`.
- Every change keeps the previous generation of contributions in memory until the application ends (others may borrow from it).
