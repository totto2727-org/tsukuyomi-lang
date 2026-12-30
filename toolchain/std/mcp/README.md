# `std/mcp`

Model Context Protocol (MCP) client and server capabilities built over `std/jsonrpc`.

## Capabilities

- `McpRouterConfig`, `McpServer`, `McpTransport`

## Key Client API

- Session lifecycle: `ClientSession`, `clientInitialization`, `withSession`
- Tools: `clientListTools`, `clientCallTool`
- Resources & prompts: `clientListResources`, `clientReadResource`, `clientListPrompts`
