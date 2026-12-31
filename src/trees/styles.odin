// Ported from pierrecomputer/pierre/packages/trees/src/style.css and utils/cssWrappers.ts (Apache-2.0)
package trees

import "core:strings"
import "hc:dom"

// The styles of the shadow tree. Colors and sizes are custom properties. User colors take precedence over theme colors, which take
// precedence over defaults:
//
//   1. --trees-*-override, set by the application on the host or above it
//   2. --trees-theme-*, set by apply_theme_to_tree
//   3. the defaults below
//
// Colors: fg, fg-muted, bg, bg-muted, input-bg, accent, border-color, indent-guide-bg, focus-ring-color, search-fg, search-bg,
// selected-fg, selected-bg, selected-focused-border-color, scrollbar-thumb, status-<git status>, git-<git status>-color.
// Layout: density (a unitless factor of paddings, gaps and indentation), gap, border-radius, font-family, font-size,
// font-weight-regular, font-weight-semibold, search-font-weight, level-gap, item-padding-x, item-margin-x, item-row-gap, icon-width,
// icon-nudge, git-lane-width, action-lane-width, scrollbar-gutter, padding-inline, focus-ring-width, focus-ring-offset.
TREE_CSS :: `@layer base, unsafe;
@layer base {
:host {
	--trees-accent: var(--trees-accent-override, #009fff);
	--trees-fg: var(--trees-fg-override, var(--trees-theme-sidebar-fg, light-dark(#6c6c71, #adadb1)));
	--trees-fg-muted: var(--trees-fg-muted-override, var(--trees-theme-sidebar-header-fg, light-dark(#84848a, #84848a)));
	--trees-bg: var(--trees-bg-override, var(--trees-theme-sidebar-bg, light-dark(#f8f8f8, #141415)));
	--trees-bg-muted: var(--trees-bg-muted-override, var(--trees-theme-list-hover-bg, light-dark(color-mix(in lab, var(--trees-accent) var(--trees-bg-alpha-light, 8%), var(--trees-bg)), color-mix(in lab, var(--trees-accent) var(--trees-bg-alpha-dark, 10%), var(--trees-bg)))));
	--trees-input-bg: var(--trees-input-bg-override, light-dark(#f8f8f8, #070707));
	--trees-added-light: #16a994;
	--trees-added-dark: #00cab1;
	--trees-ignored-light: #adadb1;
	--trees-ignored-dark: #4a4a4e;
	--trees-modified-light: #1ca1c7;
	--trees-modified-dark: #08c0ef;
	--trees-renamed-light: #d5a910;
	--trees-renamed-dark: #ffd452;
	--trees-untracked-light: #16a994;
	--trees-untracked-dark: #00cab1;
	--trees-deleted-light: #ff2e3f;
	--trees-deleted-dark: #ff6762;
	--trees-border-color: var(--trees-border-color-override, var(--trees-theme-sidebar-border, light-dark(#eeeeef, #070707)));
	--trees-indent-guide-bg: var(--trees-indent-guide-bg-override, color-mix(in lab, var(--trees-fg-muted) 25%, transparent));
	--trees-density: var(--trees-density-override, 1);
	--trees-border-radius: var(--trees-border-radius-override, calc(6px * var(--trees-density)));
	--trees-font-family: var(--trees-font-family-override, system-ui);
	--trees-font-size: var(--trees-font-size-override, 13px);
	--trees-font-weight-regular: var(--trees-font-weight-regular-override, 400);
	--trees-font-weight-semibold: var(--trees-font-weight-semibold-override, 600);
	--trees-focus-ring-color: var(--trees-focus-ring-color-override, var(--trees-theme-focus-ring, var(--trees-accent)));
	--trees-focus-ring-width: var(--trees-focus-ring-width-override, 1px);
	--trees-focus-ring-offset: var(--trees-focus-ring-offset-override, -1px);
	--trees-search-fg: var(--trees-search-fg-override, var(--trees-theme-input-fg, var(--trees-fg)));
	--trees-search-font-weight: var(--trees-search-font-weight-override, 600);
	--trees-search-bg: var(--trees-search-bg-override, var(--trees-theme-input-bg, var(--trees-input-bg)));
	--trees-scrollbar-thumb: var(--trees-scrollbar-thumb-override, var(--trees-theme-scrollbar-thumb, color-mix(in lab, var(--trees-fg) 25%, var(--trees-bg))));
	--trees-selected-fg: var(--trees-selected-fg-override, var(--trees-theme-list-active-selection-fg, var(--trees-fg)));
	--trees-selected-bg: var(--trees-selected-bg-override, var(--trees-theme-list-active-selection-bg, light-dark(color-mix(in lab, var(--trees-accent) 12%, var(--trees-bg)), color-mix(in lab, var(--trees-accent) 15%, var(--trees-bg)))));
	--trees-selected-focused-border-color: var(--trees-selected-focused-border-color-override, var(--trees-theme-focus-ring, var(--trees-accent)));
	--trees-status-added: var(--trees-status-added-override, var(--trees-theme-git-added-fg, light-dark(var(--trees-added-light), var(--trees-added-dark))));
	--trees-status-ignored: var(--trees-status-ignored-override, var(--trees-theme-git-ignored-fg, light-dark(var(--trees-ignored-light), var(--trees-ignored-dark))));
	--trees-status-modified: var(--trees-status-modified-override, var(--trees-theme-git-modified-fg, light-dark(var(--trees-modified-light), var(--trees-modified-dark))));
	--trees-status-renamed: var(--trees-status-renamed-override, var(--trees-theme-git-renamed-fg, light-dark(var(--trees-renamed-light), var(--trees-renamed-dark))));
	--trees-status-untracked: var(--trees-status-untracked-override, var(--trees-theme-git-untracked-fg, light-dark(var(--trees-untracked-light), var(--trees-untracked-dark))));
	--trees-status-deleted: var(--trees-status-deleted-override, var(--trees-theme-git-deleted-fg, light-dark(var(--trees-deleted-light), var(--trees-deleted-dark))));
	--trees-git-modified-color: var(--trees-git-modified-color-override, var(--trees-status-modified));
	--trees-git-added-color: var(--trees-git-added-color-override, var(--trees-status-added));
	--trees-git-ignored-color: var(--trees-git-ignored-color-override, var(--trees-status-ignored));
	--trees-git-deleted-color: var(--trees-git-deleted-color-override, var(--trees-status-deleted));
	--trees-git-renamed-color: var(--trees-git-renamed-color-override, var(--trees-status-renamed));
	--trees-git-untracked-color: var(--trees-git-untracked-color-override, var(--trees-status-untracked));
	--trees-level-gap: var(--trees-level-gap-override, calc(8px * var(--trees-density)));
	--trees-item-padding-x: var(--trees-item-padding-x-override, calc(8px * var(--trees-density)));
	--trees-item-margin-x: var(--trees-item-margin-x-override, calc(2px * var(--trees-density)));
	--trees-item-row-gap: var(--trees-item-row-gap-override, calc(6px * var(--trees-density)));
	--trees-icon-width: var(--trees-icon-width-override, 16px);
	--trees-icon-nudge: var(--trees-icon-nudge-override, calc(1px * var(--trees-density)));
	--trees-row-height: var(--trees-item-height, 30px);
	--trees-git-lane-width: var(--trees-git-lane-width-override, 12px);
	--trees-action-lane-width: var(--trees-action-lane-width-override, calc(var(--trees-icon-width) + 2px));
	--trees-context-menu-trigger-inline-offset: calc(var(--trees-padding-inline) + var(--trees-item-padding-x) - var(--trees-focus-ring-width));
	--trees-scrollbar-gutter: var(--trees-scrollbar-gutter-override, 6px);
	--trees-padding-inline: var(--trees-padding-inline-override, 16px);
	color-scheme: light dark;
	display: flex;
	flex-direction: column;
	font-size: var(--trees-font-size);
	color: var(--trees-fg);
	background-color: var(--trees-bg);
	font-family: var(--trees-font-family);
	font-weight: var(--trees-font-weight-regular);
}
:host([data-file-tree-virtualized='true']) {
	height: 100%;
	overflow: hidden;
}
[data-file-tree-virtualized-wrapper='true'] {
	height: 100%;
	overflow: hidden;
	display: flex;
	flex-direction: column;
}
[data-file-tree-virtualized-root='true'] {
	height: 100%;
	display: flex;
	flex-direction: column;
	overflow: hidden;
}
[data-file-tree-virtualized-scroll='true'] {
	--trees-scrollbar-thumb-current: transparent;
	overflow-y: auto;
	scrollbar-gutter: stable;
	&:hover {
		--trees-scrollbar-thumb-current: var(--trees-scrollbar-thumb);
	}
	&::-webkit-scrollbar {
		width: var(--trees-scrollbar-gutter);
		height: var(--trees-scrollbar-gutter);
	}
	&::-webkit-scrollbar-track {
		background: transparent;
	}
	&::-webkit-scrollbar-thumb {
		background-color: var(--trees-scrollbar-thumb-current);
		border: 1px solid transparent;
		background-clip: content-box;
		border-radius: calc(var(--trees-scrollbar-gutter) / 2);
	}
	&::-webkit-scrollbar-corner {
		background-color: transparent;
	}
}
[data-file-tree-virtualized-scroll='true'] {
	position: relative;
	overflow-y: auto;
	flex: 1 1 0;
	min-height: 0;
	padding-inline: max(calc(var(--trees-padding-inline) - var(--trees-item-margin-x)), 0px) max(calc(var(--trees-padding-inline) - var(--trees-item-margin-x) - var(--trees-scrollbar-gutter)), 0px);
}
[data-file-tree-sticky-overlay='true'] {
	position: sticky;
	top: 0;
	height: 0;
	z-index: 4;
	overflow: visible;
	pointer-events: none;
}
[data-file-tree-sticky-overlay-content='true'] {
	background-color: var(--trees-bg);
	position: relative;
	pointer-events: none;
}
[data-file-tree-search-container] {
	display: flex;
	padding: 0;
	padding-inline: var(--trees-padding-inline);
	margin-bottom: var(--trees-item-row-gap);
}
[data-file-tree-search-input] {
	--trees-focus-ring-width: 2px;
	font-family: var(--trees-font-family);
	font-size: var(--trees-font-size);
	flex: 1;
	height: var(--trees-row-height);
	margin-block: 1px;
	padding-inline: var(--trees-item-padding-x);
	line-height: var(--trees-row-height);
	color: var(--trees-search-fg);
	background-color: var(--trees-search-bg);
	border: 1px solid var(--trees-border-color);
	border-radius: var(--trees-border-radius);
	outline: none;
	&::placeholder {
		color: color-mix(in lab, var(--trees-search-fg) 65%, var(--trees-search-bg));
	}
	&:focus-visible,
	&[data-file-tree-search-input-fake-focus='true'] {
		outline: var(--trees-focus-ring-width) solid var(--trees-focus-ring-color);
		outline-offset: var(--trees-focus-ring-offset);
	}
}
[role='tree'] {
	position: relative;
	display: flex;
	flex-direction: column;
	gap: var(--trees-gap-override, 0);
}
[data-type='item'] {
	color: inherit;
	font-family: var(--trees-font-family);
	font-size: var(--trees-font-size);
	text-align: start;
	outline: none;
	background-color: var(--trees-bg);
	border: none;
	position: relative;
	padding: 0 var(--trees-item-padding-x);
	margin: 0 var(--trees-item-margin-x);
	cursor: pointer;
	user-select: none;
	display: flex;
	flex: 0 0 var(--trees-row-height);
	align-items: center;
	height: var(--trees-row-height);
	line-height: var(--trees-row-height);
	gap: var(--trees-item-row-gap);
	border-radius: var(--trees-border-radius);
	&:hover,
	&[data-item-context-hover='true'] {
		background-color: var(--trees-bg-muted);
	}
	&[data-item-focused='true'],
	&:focus-visible {
		z-index: 2;
		&::before {
			position: absolute;
			inset: 0;
			content: '';
			display: block;
			border-radius: var(--trees-border-radius);
			outline: var(--trees-focus-ring-width) solid var(--trees-focus-ring-color);
			outline-offset: var(--trees-focus-ring-offset);
			pointer-events: none;
		}
		&[data-item-selected='true']::before {
			outline-color: var(--trees-selected-focused-border-color);
		}
	}
	&[data-item-selected='true'] {
		color: var(--trees-selected-fg);
		background-color: var(--trees-selected-bg);
		z-index: 3;
		[data-item-section='icon'] {
			color: var(--trees-selected-fg);
		}
	}
	&[data-item-search-match='true'] {
		font-weight: var(--trees-search-font-weight);
	}
}
[data-type='item'][data-file-tree-sticky-row='true'] {
	pointer-events: auto;
}
[data-type='item'][data-item-selected-below] {
	border-bottom-left-radius: 0;
	border-bottom-right-radius: 0;
}
[data-type='item'][data-item-selected-above] {
	border-top-left-radius: 0;
	border-top-right-radius: 0;
}
[data-item-flattened-path] {
	overflow: hidden;
	text-overflow: ellipsis;
	white-space: pre;
	direction: ltr;
}
[data-item-flattened-subitems] {
	display: flex;
	align-items: center;
	direction: ltr;
	unicode-bidi: isolate;
}
[data-item-flattened-subitem] {
	min-width: 0;
	flex: 1 1 0;
	max-width: max-content;
	overflow: hidden;
	text-overflow: ellipsis;
	unicode-bidi: isolate;
}
[data-item-flattened-separator] {
	margin-inline: 2px;
}
[data-flattened-truncation='keep-last'] {
	& [data-item-flattened-subitems]:not([data-renaming]) {
		& > [data-item-flattened-subitem]:not([data-last]) {
			flex: 1 0 2em;
		}
		& > [data-last] {
			flex: 0 1 auto;
		}
	}
	& [data-item-flattened-path] {
		direction: rtl;
		text-align: left;
	}
}
[data-flattened-truncation='end']
	[data-item-flattened-subitems]:not([data-renaming]) {
	display: inline;
}
[data-item-flattened-subitems][data-renaming] {
	justify-content: flex-end;
}
[data-item-flattened-subitem][data-renaming] {
	flex: 0 0 min(10em, 100%);
}
[data-item-flattened-subitem]:hover,
[data-item-flattened-subitem-drag-target='true'] {
	text-decoration: underline;
}
[data-item-section='icon'] {
	flex-shrink: 0;
	display: flex;
	align-items: center;
	justify-content: center;
	color: var(--trees-fg-muted);
	width: var(--trees-icon-width);
}
[data-item-section='icon'] > [data-icon-name='file-tree-icon-chevron'] {
	transform: translate(0, var(--trees-icon-nudge));
}
[data-item-section='content'] {
	container: trees-label / inline-size;
	display: flex;
	flex: 1;
	min-width: 0;
	align-items: center;
	gap: var(--trees-item-row-gap);
}
[data-item-section='load-label'] {
	overflow: hidden;
	color: var(--trees-fg-muted);
	text-overflow: ellipsis;
	white-space: nowrap;
}
[data-item-label] {
	flex: 0 1 auto;
	min-width: 0;
	max-width: 100%;
	overflow: hidden;
}
[data-item-section='decoration'] {
	flex: 1 1 0;
	min-width: 0;
	display: flex;
	justify-content: flex-end;
	text-align: end;
	overflow: hidden;
	color: var(--trees-fg-muted);
}
[data-item-section='decoration'] > span {
	min-width: 0;
	max-width: 100%;
	display: inline-flex;
	align-items: center;
	justify-content: flex-end;
	overflow: hidden;
	text-overflow: ellipsis;
	white-space: nowrap;
}
[data-item-section='git'],
[data-item-section='action'] {
	flex: 0 0 auto;
	display: flex;
	align-items: center;
	justify-content: center;
}
[data-item-section='git'] {
	width: var(--trees-git-lane-width);
}
[data-item-section='action'] {
	width: var(--trees-action-lane-width);
	color: var(--trees-fg-muted);
	pointer-events: none;
}
[data-item-section='git'] > span,
[data-item-section='action'] > span {
	width: 100%;
	display: inline-flex;
	align-items: center;
	justify-content: center;
}
[data-item-action-affordance='decorative'] {
	opacity: 0.85;
}
[data-item-rename-input] {
	width: 100%;
	min-width: 0;
	height: calc(var(--trees-row-height) - 4px);
	font-family: inherit;
	font-size: inherit;
	color: inherit;
	background-color: transparent;
	border: 0;
	padding-inline: 6px;
	outline: none;
	box-sizing: border-box;
}
[data-item-section='content'][data-renaming]
	~ [data-item-section='action'],
[data-item-section='content'][data-renaming]
	> [data-item-section='decoration'] {
	display: none;
}
[aria-expanded='false'][data-item-type='folder'] > [data-item-section='icon'] > [data-icon-name='file-tree-icon-chevron'] {
	transform: rotate(-90deg) translate(calc(var(--trees-icon-nudge) / 2 * -1), calc(var(--trees-icon-nudge) / 2));
}
[data-item-section='spacing'] {
	display: flex;
	flex-direction: row;
	align-items: center;
	justify-content: center;
	height: var(--trees-row-height);
	padding-left: calc(calc(var(--trees-icon-width) / 2) - 0.5px);
	&:empty {
		padding-left: 0;
	}
}
[data-item-section='spacing-item'] {
	transform: translateX(-0.25px);
	display: inline-block;
	border-left: 1px solid var(--trees-indent-guide-bg);
	height: 100%;
	margin-right: calc(var(--trees-level-gap) - 1px);
	opacity: 0;
	transition: opacity 150ms ease;
	& + & {
		margin-left: calc(var(--trees-item-row-gap) + calc(var(--trees-icon-width) / 2) - 0.5px);
	}
}
:host(:hover) [data-item-section='spacing-item'] {
	opacity: 0.75;
}
[data-item-contains-git-change='true'] > [data-item-section='git'] {
	color: var(--trees-git-modified-color);
	opacity: 0.5;
}
[data-item-git-status] {
	&
		> :where([data-item-section='icon'])
		> :where(:not([data-icon-name='file-tree-icon-chevron'])) {
		color: var(--trees-item-git-status-color);
	}
	& > [data-item-section='content'] {
		color: var(--trees-item-git-status-color);
	}
	& > [data-item-section='git'] {
		color: var(--trees-item-git-status-color);
		font-weight: var(--trees-font-weight-semibold);
	}
}
[data-item-git-status='added'] {
	--trees-item-git-status-color: var(--trees-git-added-color);
}
[data-item-git-status='deleted'] {
	--trees-item-git-status-color: var(--trees-git-deleted-color);
}
[data-item-git-status='ignored'] {
	--trees-item-git-status-color: var(--trees-git-ignored-color);
	& > [data-item-section='icon'] {
		opacity: 0.5;
	}
}
[data-item-section='git'] [data-icon-name='file-tree-icon-dot'] {
	transform: translateY(calc(0.65ex - 50%));
}
[data-item-git-status='modified'] {
	--trees-item-git-status-color: var(--trees-git-modified-color);
}
[data-item-git-status='renamed'] {
	--trees-item-git-status-color: var(--trees-git-renamed-color);
}
[data-item-git-status='untracked'] {
	--trees-item-git-status-color: var(--trees-git-untracked-color);
}
[data-item-drag-target='true'] {
	background-color: var(--trees-selected-bg);
}
[data-item-dragging='true'] {
	opacity: 0.5;
}
[data-type='header-slot'] {
	display: block;
	flex: 0 0 auto;
}
[data-type='context-menu-wash'] {
	position: absolute;
	inset: 0;
	z-index: 3;
	background-color: transparent;
}
[data-type='context-menu-anchor'] {
	position: absolute;
	top: 0;
	right: var(--trees-context-menu-trigger-inline-offset);
	z-index: 4;
	display: none;
	align-items: center;
	&[data-visible='true'] {
		display: flex;
	}
}
[data-type='context-menu-anchor'][data-is-scrolling] {
	display: none;
}
[data-type='context-menu-anchor'] > slot[name='context-menu'] {
	display: block;
	width: 0;
	min-width: 0;
	flex: 0 0 0;
	overflow: visible;
}
[data-type='context-menu-trigger'] {
	all: unset;
	align-items: center;
	justify-content: center;
	width: var(--trees-action-lane-width);
	color: var(--trees-fg-muted);
	cursor: pointer;
	font-family: var(--trees-font-family);
	font-size: var(--trees-font-size);
	border-top-right-radius: var(--trees-border-radius);
	border-bottom-right-radius: var(--trees-border-radius);
	margin: var(--trees-focus-ring-width);
	height: calc(var(--trees-row-height) - var(--trees-focus-ring-width) * 2);
	border-width: 0;
	transition: color 120ms ease;
	display: flex;
}
[data-type='context-menu-trigger']:hover,
[data-type='context-menu-trigger'][aria-expanded='true'] {
	color: var(--trees-fg);
}
[data-truncate-container] {
	display: block;
	min-width: 0;
	max-width: 100%;
	overflow: hidden;
	text-overflow: ellipsis;
	white-space: pre;
	direction: ltr;
}
[data-truncate-container='fruncate'] {
	direction: rtl;
	text-align: left;
}
[data-truncate-content] {
	direction: ltr;
	unicode-bidi: isolate;
}
[data-truncate-priority] {
	display: flex;
	unicode-bidi: isolate;
	direction: ltr;
}
[data-truncate-priority] > [data-truncate-container] {
	display: inline;
}
[data-truncate-priority='start'] > :first-child,
[data-truncate-priority='end'] > :last-child {
	flex-shrink: 0;
}
@container trees-label (width < 5em) {
	[data-truncate-priority] {
		display: inline;
	}
}
@container trees-label (width < 7em) {
	[data-truncate-size='medium'] {
		display: inline;
	}
}
@container trees-label (width < 12em) {
	[data-truncate-size='long'] {
		display: inline;
	}
}
@container trees-label (width < 8em) {
	[data-item-flattened-subitems]:not([data-renaming]) {
		display: inline;
	}
}
@container trees-label (width < 16em) {
	[data-item-flattened-subitems]:is([data-segments='4'], [data-segments='7'], [data-segments='13']):not([data-renaming]) {
		display: inline;
	}
}
@container trees-label (width < 32em) {
	[data-item-flattened-subitems]:is([data-segments='7'], [data-segments='13']):not([data-renaming]) {
		display: inline;
	}
}
[data-item-flattened-subitems][data-segments='13']:not([data-renaming]) {
	display: inline;
}

/* ---- Hypercode ---- */

[data-file-tree-virtualized-list] {
	position: relative;
	min-height: 100%;
	width: 100%;
}
/* The mounted rows. The rows inside are positioned with 'top' and leave the flow. */
[data-file-tree-virtualized-window] {
	position: absolute;
	inset-inline: 0;
	top: 0;
	background-color: var(--trees-bg);
	isolation: isolate;
}
[data-file-tree-virtualized-rows] {
	position: absolute;
	inset-inline: 0;
	top: 0;
	height: 0;
}
[data-file-tree-virtualized-rows] > [data-type='item'],
[data-file-tree-sticky-overlay-content] > [data-type='item'] {
	position: absolute;
	inset-inline: 0;
	top: 0;
}
[data-item-parked] {
	opacity: 0;
	pointer-events: none;
}
[data-file-tree-stream-gap] {
	position: absolute;
	inset-inline: 12px;
	line-height: var(--trees-row-height);
	text-align: center;
	opacity: 0.65;
}
[data-item-section='icon'] > canvas,
[data-item-section='git'] canvas,
[data-item-section='action'] canvas,
[data-item-section='decoration'] canvas,
[data-item-action] canvas,
[data-type='context-menu-trigger'] canvas {
	display: block;
	flex: none;
	pointer-events: none;
}
[data-icon-codicon] {
	display: flex;
	flex: none;
	align-items: center;
	justify-content: center;
	font-family: codicon;
	font-weight: normal;
	line-height: 1;
	pointer-events: none;
}
:host [data-item-section='spacing-item'][data-item-active-guide] {
	opacity: 1;
}
[data-item-flattened-separator] {
	flex: none;
}
[data-item-highlight] {
	color: var(--trees-highlight-fg-override, var(--trees-theme-list-highlight-fg, var(--trees-accent)));
	font-weight: var(--trees-font-weight-semibold);
}
[data-item-custom] {
	display: flex;
	flex: 1 1 auto;
	min-width: 0;
	align-items: center;
	overflow: hidden;
}
[data-item-section='detail'] {
	flex: 0 2 auto;
	min-width: 0;
	overflow: hidden;
	color: var(--trees-fg-muted);
	font-size: 0.9em;
	text-overflow: ellipsis;
	white-space: pre;
}
[data-item-selected='true'] > [data-item-section='content'] > [data-item-section='detail'] {
	color: inherit;
	opacity: 0.8;
}
[data-item-rename-input] {
	line-height: normal;
	color: var(--trees-search-fg);
	background-color: var(--trees-search-bg);
	border-radius: 2px;
}
[data-item-rename-input][aria-invalid='true'] {
	outline: 1px solid var(--trees-error-fg-override, var(--trees-theme-error-fg, var(--trees-status-deleted)));
	outline-offset: -1px;
}
/* Trailing buttons take their space only while they show, like the actions of editor views. */
[data-item-section='actions'] {
	display: none;
	flex: 0 0 auto;
	align-items: center;
	gap: 2px;
}
[data-type='item']:hover > [data-item-section='actions'],
[data-type='item'][data-item-focused='true'] > [data-item-section='actions'],
[data-type='item'][data-item-context-hover='true'] > [data-item-section='actions'] {
	display: flex;
}
[data-item-section='content'][data-renaming] ~ [data-item-section='actions'] {
	display: none !important;
}
[data-item-action] {
	display: flex;
	align-items: center;
	justify-content: center;
	min-width: 20px;
	height: min(20px, var(--trees-row-height));
	border-radius: 4px;
	color: var(--trees-fg-muted);
	cursor: pointer;
}
[data-item-selected='true'] [data-item-action] {
	color: inherit;
}
[data-item-action]:hover {
	color: var(--trees-fg);
	background-color: color-mix(in lab, var(--trees-fg) 14%, transparent);
}
[data-item-action][aria-disabled='true'] {
	opacity: 0.4;
	cursor: default;
}
[data-file-tree-drop-root] {
	background-color: var(--trees-selected-bg);
}
/* Recycled elements are hidden, whatever their display is. */
[hidden] {
	display: none !important;
}
}
`

// Application styles for the shadow tree. They win over TREE_CSS.
@(private)
wrap_unsafe_css :: proc(css: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({"@layer base, unsafe;\n@layer unsafe {\n", css, "\n}"}, allocator)
}

// Parsed once and shared by all trees.
@(private = "file")
tree_sheet: ^dom.Sheet

@(private)
get_tree_sheet :: proc() -> ^dom.Sheet {
	if tree_sheet == nil do tree_sheet = dom.sheet_create(TREE_CSS)
	return tree_sheet
}
