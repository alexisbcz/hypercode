// Written for Hypercode. Stands in for vs/workbench/api/node/proxyResolver.ts, which patches http, https, tls, net and fetch with
// @vscode/proxy-agent. Extensions get Node's own modules, unchanged. Node reads HTTP_PROXY and NO_PROXY with NODE_USE_ENV_PROXY=1.
export function connectProxyResolver(): void { }
