# Gaps: `src/dap`

- Tried on macOS with lldb-dap, debugpy, Delve and js-debug.
- **Transports**: stdio, TCP and Unix sockets. No Windows named pipes, no `inlineImplementation` or extension-host adapters.
- **Types** come from `debugProtocol.d.ts` through `scripts/gen/dap_protocol.py`. Fields that the adapter adds itself (`launch`, `attach`, `restart`
  data) stay `base.Js_Value`. A malformed answer is an error, a malformed element of a list of breakpoints is an empty one, so that places fit.
- **Shared with `src/lsp`**: framing, process and sockets are a copy (about 700 lines), because `lsp` was not mine to change.

## Windows

- Type-checked only; see `scripts/windows_sys_test`.
- The path of a `Unix_Endpoint` is the name of a pipe, `\\.\pipe\...`.
