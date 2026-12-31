# ext_host

Not built, or different from VS Code:

- **Reconnection**: a host that loses its socket ends, and the editor starts a new one. Messages are not replayed (upstream needs that for remotes).
- **Crashes**: two automatic restarts within five minutes, then the user must restart. Upstream asks at once.
- **NODE_OPTIONS** and the like are removed from the environment of the host, so that settings of a shell cannot change it.
- **Text**: messages are UTF-8. A lone surrogate in a string of an extension becomes U+FFFD.
- **Proxy**: `http.proxy` and its relatives are not applied. Node itself uses HTTP_PROXY and NO_PROXY only with NODE_USE_ENV_PROXY=1.
- **Workers and other hosts**: extensions that only have `browser` (web extensions) do not run. There is no second host and no extension affinity.
- **Shims** in `scripts/ext_host/`, in place of parts that are native or not wanted:
  - `spdlog.mjs` writes the log of the host with `fs` and rotates it by size.
  - `native_watchdog.mjs` ends the host when its editor is gone, from a thread of its own, also while an extension blocks the host.
  - `proxy_resolver.ts` leaves the network functions of Node alone; `tunnel_service.ts` and `browser_tunnel_proxy.ts` offer no ports.
  - `search.ts` has no file and text search inside the host (the editor searches), `mcp.ts` no servers.
  - `unavailable.mjs` stands for optional packages and throws when it is used.

## Linux

- The other end of the socket is checked with `SO_PEERCRED` (process and user). In a container whose process ids are mapped the check fails and
  the host is refused.

## Windows

- Checked on Windows Server 2025 by `scripts/windows_sys_test`, which starts the host with the Node of the system.
- The host talks through a named pipe that only this user may open, and only the started Node process is accepted.
