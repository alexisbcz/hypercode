# Gaps: `src/dap`

- Nothing has been run: the package type-checks and links, no adapter has been talked to yet.
- **Transports**: stdio, TCP and Unix sockets. No Windows named pipes, no `inlineImplementation` or extension-host adapters.
- **Types** come from `debugProtocol.d.ts` through `scripts/gen/dap_protocol.py`. Fields that the adapter adds itself (`launch`, `attach`, `restart`
  data) stay `base.Js_Value`. A malformed answer is an error, a malformed element of a list of breakpoints is an empty one, so that places fit.
- **Shared with `src/lsp`**: framing, process and sockets are a copy (about 700 lines), because `lsp` was not mine to change.
