// Written for Hypercode. Stands in for @vscode/native-watchdog: ends this process when its parent is gone, also while an extension
// blocks the event loop. A thread of its own does the watching.
import { Worker } from 'node:worker_threads';

const WATCH = `
const { workerData } = require('node:worker_threads');
let gone = 0;
setInterval(() => {
	try { process.kill(workerData.parent, 0); gone = 0; } catch (e) { if (e.code !== 'EPERM') { gone++; } }
	// The main thread gets some seconds to say goodbye to the extensions
	if (gone >= 8) { process.kill(workerData.self, 'SIGKILL'); }
}, 1000);`;

export function start(parent) {
	const worker = new Worker(WATCH, {
		eval: true, workerData: { parent, self: process.pid }, env: {}, execArgv: [], stdin: false,
		resourceLimits: { maxOldGenerationSizeMb: 8, maxYoungGenerationSizeMb: 1, codeRangeSizeMb: 4, stackSizeMb: 1 },
	});
	worker.on('error', () => { });
	worker.unref();
}
