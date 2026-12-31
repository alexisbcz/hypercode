// Written for Hypercode. Stands in for @vscode/spdlog (a native module): the part of its interface that
// vs/platform/log/node/spdlogLog.ts uses. One log file, rotated by size: name.log, name.1.log, name.2.log ...
import * as fs from 'node:fs';
import * as path from 'node:path';

const LEVELS = ['trace', 'debug', 'info', 'warning', 'error', 'critical', 'off'];

class Logger {
	constructor(file, maxBytes, maxFiles) {
		this.file = file;
		this.maxBytes = maxBytes;
		this.maxFiles = maxFiles;
		this.level = 2;
		this.plain = false;
		this.lines = [];
		this.timer = undefined;
		fs.mkdirSync(path.dirname(file), { recursive: true });
		try { this.size = fs.statSync(file).size; } catch { this.size = 0; }
	}
	write(level, message) {
		if (level < this.level) { return; }
		const d = new Date();
		const two = n => String(n).padStart(2, '0');
		this.lines.push(this.plain ? message
			: `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())} ${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`
			+ `.${String(d.getMilliseconds()).padStart(3, '0')} [${LEVELS[level]}] ${message}\n`);
		if (level >= 4) { this.flush(); } else { this.timer ??= setTimeout(() => this.flush(), 100).unref(); }
	}
	flush() {
		clearTimeout(this.timer);
		this.timer = undefined;
		if (this.lines.length === 0) { return; }
		const data = Buffer.from(this.lines.join(''));
		this.lines = [];
		try {
			if (this.size > 0 && this.size + data.length > this.maxBytes) { this.rotate(); }
			fs.appendFileSync(this.file, data);
			this.size += data.length;
		} catch { /* a full disk or a deleted folder must not end the host */ }
	}
	rotate() {
		const { dir, name, ext } = path.parse(this.file);
		const nth = n => n === 0 ? this.file : path.join(dir, `${name}.${n}${ext}`);
		if (this.maxFiles <= 1) {
			fs.truncateSync(this.file);
		} else {
			for (let n = this.maxFiles - 1; n > 0; n--) { try { fs.renameSync(nth(n - 1), nth(n)); } catch { /* not there yet */ } }
		}
		this.size = 0;
	}
	trace(m) { this.write(0, m); }
	debug(m) { this.write(1, m); }
	info(m) { this.write(2, m); }
	warn(m) { this.write(3, m); }
	error(m) { this.write(4, m); }
	critical(m) { this.write(5, m); }
	setLevel(level) { this.level = level; }
	setPattern() { }
	clearFormatters() { this.plain = true; }
	drop() { this.flush(); }
}

export function setFlushOn() { }
export async function createAsyncRotatingLogger(_name, file, maxBytes, maxFiles) { return new Logger(file, maxBytes, maxFiles); }
