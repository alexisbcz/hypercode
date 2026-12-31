// The built-in stylesheet. Smaller than a browser's: controls start without native decoration beyond a thin border, because every
// ported view styles them itself.
package dom

UA_CSS :: `
html, body, div, p, h1, h2, h3, h4, h5, h6, ul, ol, dl, dt, dd, pre, blockquote, hr, section, article, aside, header, footer, nav, main,
figure, figcaption, form, fieldset, legend, details, address, center, dialog, optgroup, option { display: block; }
head, style, script, template, title, link, meta, base, noscript, datalist, defs, symbol, linearGradient, dialog:not([open]),
[hidden], details:not([open]) > :not(summary) { display: none; }
slot { display: contents; }
body { margin: 8px; }
p, dl, blockquote, figure, ul, ol, pre { margin-top: 1em; margin-bottom: 1em; }
blockquote, figure { margin-left: 40px; margin-right: 40px; }
dd { margin-left: 40px; }
ul, ol { padding-left: 40px; list-style-type: disc; }
ol { list-style-type: decimal; }
ul ul, ol ul { list-style-type: circle; margin-top: 0; margin-bottom: 0; }
ul ol, ol ol { margin-top: 0; margin-bottom: 0; }
ul ul ul, ol ul ul, ul ol ul, ol ol ul { list-style-type: square; }
li { display: list-item; }
summary { display: block; }
h1 { font-size: 2em; margin: 0.67em 0; font-weight: 700; }
h2 { font-size: 1.5em; margin: 0.83em 0; font-weight: 700; }
h3 { font-size: 1.17em; margin: 1em 0; font-weight: 700; }
h4 { margin: 1.33em 0; font-weight: 700; }
h5 { font-size: 0.83em; margin: 1.67em 0; font-weight: 700; }
h6 { font-size: 0.67em; margin: 2.33em 0; font-weight: 700; }
b, strong { font-weight: 700; }
i, em, cite, var, dfn, address { font-style: italic; }
code, kbd, samp, tt, pre { font-family: monospace; }
code, kbd, samp, tt { font-size: 0.8125em; }
pre { font-size: 0.8125em; white-space: pre; }
pre code { font-size: inherit; }
small { font-size: 0.83em; }
sub { font-size: 0.83em; vertical-align: sub; }
sup { font-size: 0.83em; vertical-align: super; }
u, ins { text-decoration: underline; }
s, strike, del { text-decoration: line-through; }
mark { background-color: #ffff00; color: #000000; }
a[href] { color: #0000ee; text-decoration: underline; cursor: pointer; }
hr { margin: 0.5em 0; border: 1px solid #808080; height: 0; box-sizing: content-box; }
table { display: table; border-spacing: 2px; border-collapse: separate; box-sizing: border-box; text-indent: 0; }
thead { display: table-header-group; }
tbody { display: table-row-group; }
tfoot { display: table-footer-group; }
tr { display: table-row; }
td, th { display: table-cell; padding: 1px; vertical-align: middle; }
th { font-weight: 700; text-align: center; }
caption { display: table-caption; text-align: center; }
img, svg, canvas { display: inline-block; }
svg { overflow: hidden; }
input, textarea, button, select {
	display: inline-block; margin: 0; font-family: system-ui; font-size: 13.3333px; font-weight: 400; font-style: normal; line-height: normal;
	letter-spacing: normal; word-spacing: normal; text-transform: none; text-indent: 0; text-align: start; color: light-dark(#000000, #ffffff);
	cursor: auto;
}
input, textarea { padding: 1px 2px; border: 1px solid light-dark(#767676, #858585); background-color: light-dark(#ffffff, #3b3b3b); }
textarea { white-space: pre-wrap; overflow-wrap: break-word; overflow: auto; font-family: monospace; }
input { overflow: hidden; white-space: pre; }
input[type="checkbox"], input[type="radio"] { padding: 0; border: 0 none; background-color: transparent; margin: 3px 3px 3px 4px; box-sizing: border-box; }
input[type="hidden"] { display: none; }
button {
	padding: 1px 6px; border: 1px solid light-dark(#767676, #858585); border-radius: 3px; background-color: light-dark(#efefef, #6b6b6b);
	text-align: center; box-sizing: border-box; cursor: default; user-select: none; white-space: nowrap;
}
button:disabled, input:disabled, textarea:disabled { color: light-dark(#10101050, #ffffff50); }
input::placeholder, textarea::placeholder { color: light-dark(#757575, #a0a0a0); }
fieldset { margin: 0 2px; padding: 0.35em 0.75em 0.625em; border: 2px solid #c0c0c0; }
:focus-visible { outline: 1px solid light-dark(#101010, #ffffff); }
dialog { position: absolute; inset: 0; margin: auto; width: fit-content; height: fit-content; padding: 1em; border: 1px solid; }
bdi { unicode-bidi: isolate; }
nobr { white-space: nowrap; }
wbr { display: inline; }
`
