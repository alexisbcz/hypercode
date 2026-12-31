// Ported from vscode/src/vs/workbench/contrib/tasks/common/problemMatcher.ts and
// vscode/extensions/typescript-language-features/package.json (MIT); lessc, node-sass, nvcc, gcc, rustc and odin written for Hypercode.
// The problem matchers that every workspace has, in the format of tasks.json.
package wb_terminal

@(private)
BUILTIN_PROBLEM_PATTERNS :: `{
 "msCompile": {
  "regexp": "^\\s*(?:\\s*\\d+>)?(\\S.*?)(?:\\((\\d+|\\d+,\\d+|\\d+,\\d+,\\d+,\\d+)\\))?\\s*:\\s+(?:(\\S+)\\s+)?((?:fatal +)?error|warning|info)\\s+(\\w+\\d+)?\\s*:\\s*(.*)$",
  "file": 1,
  "location": 2,
  "severity": 4,
  "code": 5,
  "message": 6
 },
 "gulp-tsc": {
  "regexp": "^([^\\s].*)\\((\\d+|\\d+,\\d+|\\d+,\\d+,\\d+,\\d+)\\):\\s+(\\d+)\\s+(.*)$",
  "file": 1,
  "location": 2,
  "code": 3,
  "message": 4
 },
 "cpp": {
  "regexp": "^(\\S.*)\\((\\d+|\\d+,\\d+|\\d+,\\d+,\\d+,\\d+)\\):\\s+(error|warning|info)\\s+(C\\d+)\\s*:\\s*(.*)$",
  "file": 1,
  "location": 2,
  "severity": 3,
  "code": 4,
  "message": 5
 },
 "csc": {
  "regexp": "^(\\S.*)\\((\\d+|\\d+,\\d+|\\d+,\\d+,\\d+,\\d+)\\):\\s+(error|warning|info)\\s+(CS\\d+)\\s*:\\s*(.*)$",
  "file": 1,
  "location": 2,
  "severity": 3,
  "code": 4,
  "message": 5
 },
 "vb": {
  "regexp": "^(\\S.*)\\((\\d+|\\d+,\\d+|\\d+,\\d+,\\d+,\\d+)\\):\\s+(error|warning|info)\\s+(BC\\d+)\\s*:\\s*(.*)$",
  "file": 1,
  "location": 2,
  "severity": 3,
  "code": 4,
  "message": 5
 },
 "lessCompile": {
  "regexp": "^\\s*(.*) in file (.*) line no. (\\d+)$",
  "message": 1,
  "file": 2,
  "line": 3
 },
 "jshint": {
  "regexp": "^(.*):\\s+line\\s+(\\d+),\\s+col\\s+(\\d+),\\s(.+?)(?:\\s+\\((\\w)(\\d+)\\))?$",
  "file": 1,
  "line": 2,
  "column": 3,
  "message": 4,
  "severity": 5,
  "code": 6
 },
 "jshint-stylish": [
  {
   "regexp": "^(.+)$",
   "file": 1
  },
  {
   "regexp": "^\\s+line\\s+(\\d+)\\s+col\\s+(\\d+)\\s+(.+?)(?:\\s+\\((\\w)(\\d+)\\))?$",
   "line": 1,
   "column": 2,
   "message": 3,
   "severity": 4,
   "code": 5,
   "loop": true
  }
 ],
 "eslint-compact": {
  "regexp": "^(.+):\\sline\\s(\\d+),\\scol\\s(\\d+),\\s(Error|Warning|Info)\\s-\\s(.+)\\s\\((.+)\\)$",
  "file": 1,
  "line": 2,
  "column": 3,
  "severity": 4,
  "message": 5,
  "code": 6
 },
 "eslint-stylish": [
  {
   "regexp": "^((?:[a-zA-Z]:)*[./\\\\]+.*?)$",
   "file": 1
  },
  {
   "regexp": "^\\s+(\\d+):(\\d+)\\s+(error|warning|info)\\s+(.+?)(?:\\s\\s+(.*))?$",
   "line": 1,
   "column": 2,
   "severity": 3,
   "message": 4,
   "code": 5,
   "loop": true
  }
 ],
 "go": {
  "regexp": "^([^:]*: )?((.:)?[^:]*):(\\d+)(:(\\d+))?: (.*)$",
  "file": 2,
  "line": 4,
  "column": 6,
  "message": 7
 },
 "tsc": {
  "regexp": "^([^\\s].*)[\\(:](\\d+)[,:](\\d+)(?:\\):\\s+|\\s+-\\s+)(error|warning|info)\\s+TS(\\d+)\\s*:\\s*(.*)$",
  "file": 1,
  "line": 2,
  "column": 3,
  "severity": 4,
  "code": 5,
  "message": 6
 },
 "lessc": {
  "regexp": "(.*)\\sin\\s(.*)\\son line\\s(\\d+),\\scolumn\\s(\\d+)",
  "message": 1,
  "file": 2,
  "line": 3,
  "column": 4
 },
 "node-sass": [
  {
   "regexp": "^{$"
  },
  {
   "regexp": "\\s*\"status\":\\s\\d+,"
  },
  {
   "regexp": "\\s*\"file\":\\s\"(.*)\",",
   "file": 1
  },
  {
   "regexp": "\\s*\"line\":\\s(\\d+),",
   "line": 1
  },
  {
   "regexp": "\\s*\"column\":\\s(\\d+),",
   "column": 1
  },
  {
   "regexp": "\\s*\"message\":\\s\"(.*)\",",
   "message": 1
  },
  {
   "regexp": "\\s*\"formatted\":\\s(.*)"
  },
  {
   "regexp": "^}$"
  }
 ],
 "nvcc": {
  "regexp": "^(.*)\\((\\d+)\\):\\s+(warning|error):\\s+(.*)",
  "kind": "location",
  "file": 1,
  "location": 2,
  "severity": 3,
  "message": 4
 },
 "gcc": {
  "regexp": "^(.*?):(\\d+):(\\d*):?\\s+(?:fatal\\s+)?(warning|error):\\s+(.*)$",
  "file": 1,
  "line": 2,
  "column": 3,
  "severity": 4,
  "message": 5
 },
 "rustc": [
  {
   "regexp": "^(warning|warn|error)(?:\\[(.*?)\\])?: (.*)$",
   "severity": 1,
   "code": 2,
   "message": 3
  },
  {
   "regexp": "^[\\s->=]*(.*?):(\\d*):(\\d*)\\s*$",
   "file": 1,
   "line": 2,
   "column": 3
  }
 ],
 "odin": {
  "regexp": "^(.+\\.odin)\\((\\d+):(\\d+)\\)\\s+(?:Syntax\\s+)?(Error|Warning):\\s+(.*)$",
  "file": 1,
  "line": 2,
  "column": 3,
  "severity": 4,
  "message": 5
 }
}`

@(private)
BUILTIN_PROBLEM_MATCHERS :: `[
 {
  "name": "msCompile",
  "label": "Microsoft compiler problems",
  "owner": "msCompile",
  "source": "cpp",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$msCompile"
 },
 {
  "name": "lessCompile",
  "label": "Less problems",
  "owner": "lessCompile",
  "source": "less",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$lessCompile",
  "severity": "error"
 },
 {
  "name": "gulp-tsc",
  "label": "Gulp TSC Problems",
  "owner": "typescript",
  "source": "ts",
  "applyTo": "closedDocuments",
  "fileLocation": [
   "relative",
   "${workspaceFolder}"
  ],
  "pattern": "$gulp-tsc"
 },
 {
  "name": "jshint",
  "label": "JSHint problems",
  "owner": "jshint",
  "source": "jshint",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$jshint"
 },
 {
  "name": "jshint-stylish",
  "label": "JSHint stylish problems",
  "owner": "jshint",
  "source": "jshint",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$jshint-stylish"
 },
 {
  "name": "eslint-compact",
  "label": "ESLint compact problems",
  "owner": "eslint",
  "source": "eslint",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$eslint-compact"
 },
 {
  "name": "eslint-stylish",
  "label": "ESLint stylish problems",
  "owner": "eslint",
  "source": "eslint",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$eslint-stylish"
 },
 {
  "name": "go",
  "label": "Go problems",
  "owner": "go",
  "source": "go",
  "applyTo": "allDocuments",
  "fileLocation": [
   "relative",
   "${workspaceFolder}"
  ],
  "pattern": "$go"
 },
 {
  "name": "tsc",
  "label": "TypeScript problems",
  "owner": "typescript",
  "source": "ts",
  "applyTo": "closedDocuments",
  "fileLocation": [
   "relative",
   "${cwd}"
  ],
  "pattern": "$tsc"
 },
 {
  "name": "tsgo-watch",
  "label": "TypeScript problems (watch mode) (Experimental)",
  "owner": "typescript",
  "source": "ts",
  "applyTo": "closedDocuments",
  "fileLocation": [
   "relative",
   "${cwd}"
  ],
  "pattern": "$tsc",
  "background": {
   "activeOnStart": true,
   "beginsPattern": {
    "regexp": "^build starting at .*$"
   },
   "endsPattern": {
    "regexp": "^build finished in .*$"
   }
  }
 },
 {
  "name": "tsc-watch",
  "label": "TypeScript problems (watch mode)",
  "owner": "typescript",
  "source": "ts",
  "applyTo": "closedDocuments",
  "fileLocation": [
   "relative",
   "${cwd}"
  ],
  "pattern": "$tsc",
  "background": {
   "activeOnStart": true,
   "beginsPattern": {
    "regexp": "^\\s*(?:message TS6032:|\\[?\\D*.{1,2}[:.].{1,2}[:.].{1,2}\\D*(├\\D*\\d{1,2}\\D+┤)?(?:\\]| -)) (Starting compilation in watch mode|File change detected\\. Starting incremental compilation)\\.\\.\\."
   },
   "endsPattern": {
    "regexp": "^\\s*(?:message TS6042:|\\[?\\D*.{1,2}[:.].{1,2}[:.].{1,2}\\D*(├\\D*\\d{1,2}\\D+┤)?(?:\\]| -)) (?:Compilation complete\\.|Found \\d+ errors?\\.) Watching for file changes\\."
   }
  }
 },
 {
  "name": "lessc",
  "label": "Lessc compiler",
  "owner": "css",
  "source": "less",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$lessc"
 },
 {
  "name": "node-sass",
  "label": "Node Sass Compiler",
  "owner": "sass",
  "source": "sass",
  "applyTo": "allDocuments",
  "fileLocation": "absolute",
  "pattern": "$node-sass"
 },
 {
  "name": "nvcc",
  "label": "CUDA compiler (nvcc) problems",
  "owner": "cpp",
  "source": "nvcc",
  "applyTo": "allDocuments",
  "fileLocation": [
   "relative",
   "${workspaceFolder}"
  ],
  "pattern": "$nvcc"
 },
 {
  "name": "gcc",
  "label": "GCC and Clang problems",
  "owner": "cpp",
  "source": "gcc",
  "applyTo": "allDocuments",
  "fileLocation": [
   "autoDetect",
   "${cwd}"
  ],
  "pattern": "$gcc"
 },
 {
  "name": "rustc",
  "label": "Rust compiler problems",
  "owner": "rustc",
  "source": "rustc",
  "applyTo": "allDocuments",
  "fileLocation": [
   "autoDetect",
   "${workspaceFolder}"
  ],
  "pattern": "$rustc"
 },
 {
  "name": "odin",
  "label": "Odin compiler problems",
  "owner": "odin",
  "source": "odin",
  "applyTo": "allDocuments",
  "fileLocation": [
   "autoDetect",
   "${cwd}"
  ],
  "pattern": "$odin"
 }
]`
