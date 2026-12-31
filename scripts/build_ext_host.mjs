// Bundles VS Code's own extension host for Node (MIT) into assets/ext_host/extension_host.mjs.
//
//   mkdir <dir> && cd <dir> && echo '{"private":true}' > package.json
//   npm install --ignore-scripts --save-exact esbuild@0.28.1 minimist@1.2.8
//   node scripts/build_ext_host.mjs <dir>
//
// The versions are those of upstream/vscode/pnpm-lock.yaml; the script checks them. Only reads upstream/. Uses no network.
// scripts/ext_host/ has the modules that take the place of native ones and of parts that a local window does not use.
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import * as fs from 'node:fs';
import * as path from 'node:path';

const root = path.resolve(import.meta.dirname, '..');
const upstream = path.join(root, 'upstream/vscode');
const src = path.join(upstream, 'src');
const shims = path.join(root, 'scripts/ext_host');
const out = path.join(root, 'assets/ext_host');
if (!process.argv[2]) { throw new Error('usage: node scripts/build_ext_host.mjs <directory with node_modules>'); }
const modules = path.resolve(process.argv[2], 'node_modules');

const lock = fs.readFileSync(path.join(upstream, 'pnpm-lock.yaml'), 'utf8');
for (const name of ['esbuild', 'minimist']) {
	const { version } = JSON.parse(fs.readFileSync(path.join(modules, name, 'package.json'), 'utf8'));
	if (!lock.includes(`\n  ${name}@${version}:\n`)) { throw new Error(`${name} ${version} is not in upstream's lockfile`); }
}
const esbuild = createRequire(path.join(modules, 'x.js'))('esbuild');

const replaced = {
	'vs/workbench/api/node/proxyResolver.ts': 'proxy_resolver.ts',
	'vs/workbench/api/node/extHostSearch.ts': 'search.ts',
	'vs/workbench/api/node/extHostMcpNode.ts': 'mcp.ts',
	'vs/workbench/api/node/extHostTunnelService.ts': 'tunnel_service.ts',
	'vs/workbench/api/node/extHostBrowserTunnelProxy.ts': 'browser_tunnel_proxy.ts',
};
const packages = {
	'@vscode/spdlog': 'spdlog.mjs',
	'@vscode/native-watchdog': 'native_watchdog.mjs',
	'@vscode/windows-process-tree': 'unavailable.mjs',
	'@vscode/windows-registry': 'unavailable.mjs',
};
// Upstream loads the watchdog with the require of the running file, which a bundler cannot see
const edits = {
	'vs/workbench/api/node/extensionHostProcess.ts': [[`watchdog = require('@vscode/native-watchdog');`, `watchdog = nativeWatchdog;`]],
};
const used = new Set();

const plugin = {
	name: 'hypercode',
	setup(build) {
		build.onResolve({ filter: /^vs\// }, a => ({ path: path.join(src, a.path.replace(/\.js$/, '.ts')) }));
		build.onResolve({ filter: /^\.\.?\// }, a => {
			const file = path.join(a.resolveDir, a.path.replace(/\.js$/, '.ts'));
			const shim = replaced[path.relative(src, file)];
			if (!shim) { return undefined; }
			used.add(shim);
			return { path: path.join(shims, shim) };
		});
		build.onResolve({ filter: /^[@a-z]/ }, a => {
			if (a.kind === 'entry-point' || a.path.startsWith('vs/')) { return undefined; }
			const shim = packages[a.path];
			if (shim) {
				used.add(shim);
				return { path: path.join(shims, shim) };
			}
			if (a.path === 'minimist') { return { path: path.join(modules, 'minimist/index.js') }; }
			return undefined; // Node's own; anything else is an error of the build
		});
		build.onLoad({ filter: /extensionHostProcess\.ts$/ }, a => {
			let contents = fs.readFileSync(a.path, 'utf8');
			for (const [from, to] of edits[path.relative(src, a.path)] ?? []) {
				if (contents.split(from).length !== 2) { throw new Error(`cannot find in ${a.path}: ${from}`); }
				contents = contents.replace(from, to);
			}
			return { contents, loader: 'ts', resolveDir: path.dirname(a.path) };
		});
	},
};

const { version } = JSON.parse(fs.readFileSync(path.join(upstream, 'package.json'), 'utf8'));
const commit = execFileSync('git', ['-C', upstream, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
// No gallery, no telemetry keys, no update address: nothing here that the host could talk to
const product = { nameShort: 'Hypercode', nameLong: 'Hypercode', applicationName: 'hypercode', urlProtocol: 'hypercode', dataFolderName: '.hypercode', version, enableTelemetry: false };
const banner = `/*! Visual Studio Code extension host ${version} (${commit}), bundled for Hypercode by scripts/build_ext_host.mjs.
 *  Copyright (c) Microsoft Corporation. MIT License. Licences of everything inside: licenses.txt */
if (typeof (await import('node:module')).registerHooks !== 'function') { console.error('HYPERCODE_NODE_TOO_OLD ' + process.version); process.exit(56); }
globalThis._VSCODE_PRODUCT_JSON = ${JSON.stringify(product)}; globalThis._VSCODE_PACKAGE_JSON = ${JSON.stringify({ version })};
globalThis._VSCODE_FILE_ROOT = import.meta.dirname;`;

const result = await esbuild.build({
	entryPoints: [path.join(src, 'vs/workbench/api/node/extensionHostProcess.ts')],
	outfile: path.join(out, 'extension_host.mjs'),
	bundle: true, minify: true, keepNames: false, charset: 'utf8', format: 'esm', platform: 'node', target: 'node22.15',
	tsconfig: path.join(src, 'tsconfig.json'),
	banner: { js: banner }, legalComments: 'none', metafile: true, logLevel: 'warning', plugins: [plugin],
});

for (const shim of [...Object.values(replaced), 'spdlog.mjs', 'native_watchdog.mjs']) {
	if (!used.has(shim)) { throw new Error(`${shim} replaces nothing any more`); }
}
const [output] = Object.values(result.metafile.outputs);
const foreign = output.imports.filter(i => i.external && !createRequire(import.meta.url)('node:module').isBuiltin(i.path));
if (foreign.length) { throw new Error(`not bundled: ${foreign.map(i => i.path)}`); }
const inputs = Object.keys(output.inputs).map(i => path.relative(upstream, path.resolve(i)));

// The section of one component in upstream's list: a title line, an address, the text, a line of dashes
const notices = fs.readFileSync(path.join(upstream, 'ThirdPartyNotices.txt'), 'utf8').replace(/\r/g, '').split(/\n-{20,}\n/);
const notice = name => notices.find(n => n.trim().startsWith(`${name} - `))?.trim();

// Licence texts: VS Code, minimist, and the libraries that are copied into VS Code's own tree
const texts = [['Visual Studio Code', fs.readFileSync(path.join(upstream, 'LICENSE.txt'), 'utf8')],
	['minimist 1.2.8', fs.readFileSync(path.join(modules, 'minimist/LICENSE'), 'utf8')]];
for (const input of inputs.filter(i => /^src\/vs\/base\/common\/\w+\/\w+\.js$/.test(i))) {
	const dir = path.join(upstream, path.dirname(input));
	const component = JSON.parse(fs.readFileSync(path.join(dir, 'cgmanifest.json'), 'utf8')).registrations[0];
	const file = fs.readdirSync(dir).find(f => /license/i.test(f));
	const header = fs.readFileSync(path.join(upstream, input), 'utf8').match(/\/\*[\s\S]*?\*\//)?.[0] ?? '';
	const full = file ? fs.readFileSync(path.join(dir, file), 'utf8') : component.licenseDetail?.join('\n') ?? notice(`${component.component.git.name} ${component.version}`);
	const text = full && `${header}\n\n${full}`.trim();
	if (!text) { throw new Error(`no licence found for ${input}`); }
	texts.push([`${path.basename(input)} ${component?.version ?? ''}`.trim(), text]);
}
fs.writeFileSync(path.join(out, 'licenses.txt'), texts.map(([name, text]) => `${'='.repeat(100)}\n${name}\n${'='.repeat(100)}\n\n${text.trim()}\n`).join('\n'));
const code = fs.readFileSync(path.join(out, 'extension_host.mjs'));
console.log(`${inputs.length} files, ${code.length} bytes, sha256 ${createHash('sha256').update(code).digest('hex')}`);
console.log('licences:', texts.map(t => t[0]).join(', '));
if (process.argv[3]) { fs.writeFileSync(process.argv[3], JSON.stringify(result.metafile)); }
