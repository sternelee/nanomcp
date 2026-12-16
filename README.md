<h1 align="center">nanomcp</h1>

<p align="center">An MCP gateway with a window: the MCP servers behind one endpoint, the tools they offer as one list, and who is using them — drawn with <a href="https://github.com/justrach/nanoui"><strong>nanoui</strong></a>.</p>

<p align="center">
  <img alt="macOS · Linux · Windows" src="https://img.shields.io/badge/macOS%20·%20Linux%20·%20Windows-555">
  <img alt="Zero dependencies" src="https://img.shields.io/badge/dependencies-0-44cc11">
  <img alt="Built in Zig 0.17" src="https://img.shields.io/badge/built%20in-Zig%200.17-f7a41d?logo=zig&logoColor=white">
  <img alt="MIT" src="https://img.shields.io/badge/license-MIT-blue">
</p>

## What it does

- **One endpoint for many servers.** The gateway speaks MCP over stdio, the
  older SSE transport, and streamable HTTP, and serves whatever is behind it
  as a single tool list, each tool named after the server it came from.
- **Servers it can reach.** A command (stdio), or a URL over SSE or HTTP,
  with headers, a token, or a sign-in.
- **Signing in upstream.** OAuth 2.1 with PKCE and dynamic client
  registration, per server, with the token stored for the next time.
- **Callers.** The gateway can be open, ask for a token of its own, or be an
  OAuth 2.1 authorization server itself, issuing tokens to the clients that
  call it, with a consent page and a token lifetime.
- **Per-client access.** A switch per client and server, and one per tier of the
  built-in tools: keep one agent off a server (say, Codex off Computer use) and
  it is offered neither that server's tools nor its name, and its calls to them
  are refused. Built-in tool tiers start off for every client and are turned on
  one client at a time.
- **Built-in tools.** The gateway can serve tools of its own, so an agent can
  work on the machine it runs on: list directories, read and search files,
  write, edit and patch them, copy, move and delete them, and run commands or
  shell scripts. Every tier is off until you turn it on, and each client gets a
  tier only once its own switch for it is turned on too.
- **The market.** Search a registry, read a package, install it into the
  configuration in one step.
- **Pasting a configuration.** The `mcpServers` block other MCP clients
  write can be pasted in as it stands, in any of the shapes they use.
- **Seven pages and a menu bar.** Servers, the market, the routes (who is
  connected and what they called), the tools, the built-in tools, client
  access, and settings; a
  bolt beside
  the clock whose menu opens the window on either of the two pages a gateway
  is looked at through, and whose title counts the connected agents.

## Get started

```sh
cd nanomcp
zig build run
```

The nanoui release pinned in `build.zig.zon` is fetched and built; no local
checkout is needed.

```sh
zig build                                                   # macOS
zig build -Dtarget=aarch64-linux-gnu --prefix zig-out/linux # Linux
zig build -Dtarget=x86_64-windows-gnu                       # Windows
```

## Tests

Tests live beside the code they describe: a
`test "a sentence describing the behaviour"`, and the ones that need a UI
drive it with `ui.Tester` offscreen.

```sh
zig build test                       # every test, the UI included
zig test src/config.zig              # one module, without the toolkit
```

Nothing in the suite opens a window, touches the clipboard, or writes outside
its own temporary directory.

## Where it keeps things

| What | Where |
| --- | --- |
| Servers and settings | `$HOME/.local/share/nanomcp/userdata/servers.json` |
| Tokens and client credentials | the same directory, one file per server, mode 0600 |
| Somewhere else for a test run | `NANOMCP_TEST_DIR=/tmp/…` |
| The gateway itself | `127.0.0.1:7331` by default |

## Headless

The window never has to be shown to look at it:

```sh
zig-out/bin/nanomcp --nanoui-snapshot=/tmp/nanomcp.png
zig-out/bin/nanomcp --nanoui-eval='…'
```

Both imply `--nanoui-hidden`, which also leaves the menu bar alone.

## Layout

`src/` holds one file per concern: `gateway.zig` (the gateway and its
request lifecycle), `mcp_endpoint.zig`, `transport_{stdio,sse,http}.zig`
(the three faces), `upstream.zig` (a connected server), `oauth.zig` and
`tokens.zig` (the authorization server and its tokens), `auth.zig`,
`sessions.zig` (who is calling), `access.zig` (which servers each client
may use), `registry.zig` (the market), `config.zig`,
`credentials.zig`, `import.zig`, `menubar.zig`, `page_*.zig` (the six
pages), `view.zig`, `state.zig`. `DESIGN.zh.md` is the full specification.

## Licence

MIT. The licence texts of what it links against are kept verbatim in the
repository's `third_party/licenses/`.
