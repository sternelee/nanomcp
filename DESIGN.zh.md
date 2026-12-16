# nanomcp 设计说明

一个带窗口的 MCP 网关：把多个 MCP 服务器聚合到一个端点、一份工具列表、一份调用记录；
六页界面，三种上游 transport，上游 OAuth，自建 OAuth 授权服务器，Market registry 搜索、
配置导入与菜单栏。

- 平台：macOS、Linux、Windows；Zig 0.17；nanoui 0.14.13；零依赖；MIT。
- 每文件 ≤600 行；无 C shim；三平台都要构建。
- 测试不开真窗口、不发合成输入（`ui.Tester`、`--nanoui-snapshot`、`--nanoui-eval`）。
- 不轮询；分配的对象要释放（`objc.Pool`）；每个 widget 行为配测试。
- 性能改动须 hillclimb（`hillclimb/`，5 场景，±5% 为噪声）。

## nanoui 接口参考

- 入口：`nanoui.App.create(init, .{.name=...})` →
  `app.newWindow(.{.title,.width,.height,.min_width,.min_height,.content=.{.view=.init(&state, viewFn)}, .should_close=.{.ctx,.func}})` → `app.run()`。
  view 签名 `fn view(s:*State, c:*ui.Context) void`，立即模式每帧跑。
- 线程 → 主线程：`objc.dispatchMain(ctx, workFn)`、`objc.dispatchAfter(ns,...)`、
  `App.after(ms, ctx, fn)`；后台算完调用 `w.redraw()` 触发重画。
- 文件描述符：`nanoui.fdwatch.readable(fd, ctx, handler)` / `.exited(pid,...)`，
  主线程回调、不轮询。
- 目录：`nanoui.path(gpa, .{.data|.cache|.home|...}, app_name)` 给出用户数据目录，
  data/cache 自动创建；`servers.json`、`gateway-tokens.json`、`credentials/` 都在这里。
- 网络：`std.http.Client`（Zig 0.17，线程安全连接池，TLS 默认开）用于 registry 与 OAuth；
  服务端用 `std.http.Server` 加自己的 accept 循环。
- Tray：`app.newTray(.{...})`、`tray.setSymbol/setMenu/setTitle`；`app.setMenu(template)`。
  window：show/hide/focus/redraw/setTitle/isVisible。
- UI 原语：column/row/card/scroll/divider/text/textf/button/checkbox/toggle/slider/
  segmented/textField/div 链式/list(虚拟化)/icon/label/badge/spacer/pressable/image；
  `ui.keys.label("⌘P")`；`Shortcut`/`c.OnShortcut`；Theme 在 `theme.zig`。
- `ui.Tester`：`t.init(gpa, .init(&state, view), .{})`、clickText/hasText/screenshot/runScript。
- Liquid Glass `.glass(.{})`；主题跟随系统 `nanoui.isDark()`。

## 配置

### 基本类型

- `Transport`: `stdio | sse | http`，label 分别为 `"stdio"`、`"SSE"`、`"HTTP"`。
- `InboundMode`: `off | token | oauth`；`RequiresToken()` = `token || oauth`；
  label `"Off"`、`"Token"`、`"Token + OAuth"`。
- 默认端口 `7331`。

### ServerConfig

字段：`id`（稳定，16 个十六进制字符；新 id 为 8 字节随机数）、`name`、`alias`、
`transport`、`enabled`（默认 `false`）、stdio 的 `command`/`args`/`env`（`"K=V"`）、
SSE/HTTP 的 `url`/`headers`（非密）/`oauth`，以及静态凭据的 `tokenHeader`/`tokenScheme`
（token 本身存凭据库，不写进配置文件）。

校验：

- `name` 必填（去空白后非空）。
- stdio：`command` 必填；不能开 OAuth 或设置 token header。
- SSE/HTTP：`url` 必填且以 `http://` 或 `https://` 开头；OAuth 与 token header 互斥；
  token header 必须是合法 header 名 `[a-zA-Z0-9_-]`。

失败消息：`"name is required"`、`"unknown transport <q>"`、
`"command is required for stdio servers"`、`"signing in is only for SSE and HTTP servers"`、
`"URL is required for <label> servers"`、`"URL must start with http:// or https://"`、
`"the token and signing in cannot both be used"`、`"<q> is not a valid header name"`。

### Config

字段：`port`、`servers`、`inbound`、`clientRules`、`builtinTools`、`sidebarCollapsed`；默认 `{port: 7331, inbound: off}`；
`Server(id)`、`Upsert`、`Remove`。

`EnsureAliases()`：alias 为空时由 name 生成——转小写，保留字母数字，`-_空格.` 转 `_`，
去掉尾部 `_`，结果为空则用 `"server"`；冲突时追加 `_2`、`_3`…，返回是否改动。

### 文件

- 路径：`<user data>/servers.json`。
- 读取：文件不存在→默认配置；`port` 为 0→7331；读后 `EnsureAliases`。
- 保存：2 空格缩进的 JSON，末尾换行；先写临时文件（0600）再原子 rename。

### 客户端访问限制

`clientRules`：`[{client, denied: [serverId…], tiers: [tierId…]}]`。
`denied` 是拒绝名单——"这个客户端不能用这些服务器"：没有规则就没有限制；同名规则的 `denied` 取并集。
`tiers` 是允许名单——"这个客户端可以用网关自己哪几档工具"（`builtin:read` / `builtin:write` /
`builtin:shell` / `builtin:unsafe_shell`）：**默认空**，没有规则、或规则里没写这一档，它就一档也拿不到。
两条名单互不影响：规则里既没有 `denied` 也没有 `tiers` 时这条规则被删掉。
读配置时含冒号的服务器 id 会被 `validId` 丢弃，所以两类 id 不会混淆。

- 客户端 = `initialize` 里 `clientInfo.name`，即 Routes 页显示的名字。
- 匹配：去首尾空白后 ASCII 不区分大小写**全名相等**（`"Codex"` = `"codex"`，
  但 `"Claude Code"` ≠ `"claude-code"`）。
- 没给名字的客户端、网关没发过会话号的调用者，对服务器不受任何规则限制；内置工具则一档也拿不到
  （允许名单只认规则里点名的客户端）。
- 生效点（`mcp_endpoint.zig`，按会话号取客户端名）：
  - `tools/list`：不列出被禁服务器的 tool。
  - `tools/call`：调用被禁服务器的 tool → 工具结果错误
    `"<name> is not available to this client"`，不到达上游。
  - `gateway__list_servers`：不描述被禁服务器，tools 计数相应减少。
  - 内置工具：`tools/list` 只列出该客户端 `tiers` 允许的档位；`tools/call` 调它没被允许的档位 → 同一句
    `"<name> is not available to this client"`，不调用处理函数。
- 改动规则后通知已打开的 SSE 流重新 `tools/list`（`notifyToolsChanged`）。
- 这是"让某个 agent 别用某个服务"的开关，不是安全边界：客户端可以报别的名字。

### 内置工具（Built-in tools）

网关自己提供的一组工具，在本进程里直接读写本机文件、启动程序，名字前缀 `gateway__`。
`builtinTools`：`{read, write, shell, unsafeShell}`，四个开关**默认全关**；只有打开某一档，
这一档的工具才会出现在 `tools/list` 里。

- 档位（`builtin_api.zig` 的 `Tier`）：
  - `read`：`list_directory`、`read_file`、`search_files`
  - `write`：`write_file`、`edit_file`、`apply_patch`、`transfer_file`
  - `shell`：`run_command`（不经过 shell；默认只允许 `safeExecutables` 名单里的程序，
    打开 `unsafeShell` 后才允许名单外的）
  - `unsafeShell`：`run_shell`（脚本交给 shell 解释，等同于该账户能做的任何事）
- 生效点（`builtin.zig`）：`tools/list` 在聚合结果之后追加全局已开启、且该客户端 `tiers` 允许的档位的工具；
  `tools/call` 命中内置工具名时先查档位——全局未开启返回工具错误
  `"<name> is not enabled in Built-in tools"`；全局开着但该客户端的规则没允许这一档，返回
  `"<name> is not available to this client"`（与服务器的措辞一致），这一档的工具也不进它的
  `tools/list`；参数按工具 schema 校验，不合则
  `"Invalid tool arguments."`；通过后才调用处理函数。
- 内置工具在 `tools/call` 里先于上游判定，与 `gateway__list_servers` 同一先例；
  上游服务器若把 alias 起成 `gateway`，同名工具会被内置工具遮蔽。
- 目录不受限：没有 allowed roots，也没有"私有路径"过滤；路径解析统一走 `resolvePath`
  （展开 `~`、相对路径补成绝对、已存在的路径解析符号链接）。
- 与 Client access 联动：两个开关都要开——Built-in tools 页的全局开关决定"给不给"，Client access
  页该客户端的档位开关决定"给谁"（允许名单，默认全关）。某档位全局关着，或没写进该客户端的规则，
  对它既不出现在 `tools/list` 里，调用也被拒；其他客户端按各自的名单来。
- 处理函数内部不做任何权限判断，权限只在这一层查一次；启动程序的调用持同一把锁，
  避免"名单外程序"开关被另一个线程读到一半。
- `run_command` 的"名单外程序"开关是 `unsafeShell` 档的：某客户端的规则没允许
  `builtin:unsafe_shell` 时，即使 `shell` 档开着且给了它，它也只能启动 `safeExecutables` 里的程序
  （`builtin.zig` 里 `allow_unsafe` 同时看全局开关和该客户端的允许名单）。
- `tools/list` 不列出被**已开启**的内置工具遮蔽的上游同名工具：调用时内置工具先判定，
  上游那份永远到不了，列出来只会让客户端看到一个它够不着的名字。内置工具没开启或该客户端
  没被允许那一档时，上游那份照常列出。
- 写入类动作的"不毁掉已有数据"约定：
  - `transfer_file` 的 `copy` / `move` 拒绝源与目标是同一条路径（两边都已解析，符号链接也算）。
  - `move` 先 `rename`（一步替换），只有文件系统替换不了（目标是非空目录，或类型不匹配）
    且调用方给了 `overwrite` 时才先删目标再重试一次；跨文件系统时先拷贝、成功后才删源。
  - `download_url` 写到目标旁的 `<path>.<hex>.part`，校验 `expectedFileSha256` 通过后才
    `rename` 就位；失败或超限时删掉临时文件，目标原有内容不动。上限在流式读取过程中累计，
    不是读完整段再判断。
  - `upload_url` 在发送前校验 `expectedFileSha256`，不符则不发。
- 输出截断按 UTF-8 边界（`builtin_api.utf8Boundary`）：截断点落在字符中间时向前退到上一个
  字符，否则 JSON 字符串会被写成字节数组。
- `search_files`：
  - 每个文件的内容读完即释放（用 `page_allocator`，请求 arena 的 `free` 收不回内存）；
    命中的行文本拷进请求 arena，不指向已释放的缓冲。
  - 跳过的文件（超过单文件上限、读不出、含零字节）在 `filesSkipped` 里报出来。
  - `truncated` 只在匹配数**多于** `maxResults` 时为真；正好等于不算被截断。
  - `fileType: "any"` 同时返回目录与文件；带 `query` 时目录不参与（目录里没有可搜的文本）。
- `apply_patch`：
  - hunk 定位对齐参考项目：头里的行号只是提示——从提示处向前扫，再从文件开头回绕；
    先精确匹配，再忽略行尾空白；后续 hunk 从上一个 hunk 写完的位置继续找（游标）；
    只含 `+` 的 hunk 没有可匹配的内容，插到提示处，`*** End of File` 时插到文件末。
  - unified diff 里一个文件的 hunk 到哪里结束，按 hunk 头声明的行数来定：被删除的行本身
    就可能以 `--- ` 开头（参考项目在这里会提前截断）。
  - 全部操作算通之前不写盘；但写盘阶段是逐个文件顺序写，不是原子的——盘满或某个文件写不进去
    时，前面已经写过的文件不会退回。
- `read_file` 的行号先钳制再做算术：`startLine` 超过 `totalLines + 1` 时按 `totalLines + 1` 算，
  调用方给一个 i64 存不下的数不会让进程崩掉。
- `run_shell` / `run_command` 的看门狗线程起不来时立刻杀掉子进程并报错，而不是让命令在
  没有任何超时保护的情况下跑下去。

### 凭据库

接口 `get/set/delete`。没有系统钥匙串，值都放在 `<user data>/credentials/`：
目录 0700，文件 0600。键：

- `oauth-token/<id>`
- `oauth-client/<id>`
- `upstream-token/<id>`
- `inbound-token`

API：上游 token 的读/判断/写；入站 token 的读/写；client 凭据
`{client_id, secret, issuer, auth_method}` 的读/保存；`SignedIn(id)`（token 非空且未过期）；
`SignOut`；按 server id 的 token store（`GetToken`/`SaveToken`）。测试用内存实现。

### 导入

接受三种形状：

- 容器键：`mcpServers`、`servers` 或 `mcp`；
- 单个服务器对象（识别 `command,url,type,transport,args,env,headers,oauth`）；
- 裸的 name → server map。

错误文案：`"there is not..."`、`"the configuration should be a JSON object"`、
`"no servers were found in that configuration"`。

单个服务器：

- name 取键名或 `name` 字段；无名字时用 command 的 basename、URL 的 host，或
  `"Imported server"`。
- `enabled` 默认 true，可被同名字段覆盖。
- transport 推断：`type`/`transport` 为 `stdio`、`sse`/`event-stream`、
  `http`/`streamable-http`；没有 type 但有 command→stdio；没有 type 但有 url→http。
- 校验失败时错误前缀 `"name: "`。
- `args`、`env` 等列表字段接受单字符串或数组；env 输出排序后的 `"K=V"`。
- 导入按 name 大小写不敏感匹配：已有→保留 id 与 alias，计入 updated；否则生成新 id，
  计入 added；之后 `EnsureAliases`。
- 摘要：`"Nothing was imported"`、`"Imported N server(s)"`、`"Updated N server(s)"`、
  `"Imported X and updated Y"`。

### 导出

- 页头 `Export…`（没有服务器时禁用）→ 弹窗 `"Export configuration"`：说明文案、
  等宽可滚动的 JSON、`Close` 与 `Copy JSON`（复制后关闭并提示 `"Configuration copied"`）。
- 形状与导入相反：`{"mcpServers": {<name>: {...}}}`，缩进 2、末尾换行。
  - 总是写 `type`（`stdio`/`sse`/`http`，或未知 transport 的原名）。
  - stdio 写 `command`、非空 `args`；`env` 写成对象 `{"K": "V"}`（`K=V` 拆开，
    没有 `=` 的整行作键、值为空）；remote 写 `url`、非空 `headers`、`oauth: true`。
  - `enabled` 只在 false 时写；重名服务器依次加 `" 2"`、`" 3"` 后缀作键。
  - 不导出令牌与登录状态：它们只在凭据库里。

## 网关

### 基本约定

- 工具名分隔符 `"__"`；元工具名 `"gateway__list_servers"`；事件上限 500。
- 状态：`disabled | connecting | ready | needs-auth | error`。
- `ToolView`：带 alias 前缀的名称、上游名、server id/name、描述、缩进后的 JSON schema。
- `ServerView`：配置、状态、错误、工具、`signedIn`。
- `Event`：时间、serverID、文本、是否错误。

### 同步

同步由一把 mutex 串行化。每次同步：

1. 刷新凭据（上游登录状态与入站 token）。
2. 配置里已删除或禁用的上游：断开、注销工具，记 `"disconnected X"`；禁用项状态设为
   `disabled` 并清掉错误。
3. 已启用但未连接的上游：状态设为 `connecting`，逐个连接并收集错误。
4. 每个连接：
   - 需要登录（非 stdio、无静态 token header，且 OAuth 或服务器要求授权）→
     `needs-auth`，记 `"X: sign in required"`；
   - 其他失败→`error`，记下原因；
   - 成功→保存上游、状态 `ready`、注册工具，记 `"X: N tools"`。
5. 每次变更通知界面。

### 工具注册

- 名称：`alias + "__" + 工具名`。
- 描述为空→`"From X."`，否则 `"[X] desc"`。
- 调用失败返回工具结果错误（不是协议错误）：`"X: err"`。
- 卸载按 server id 删除工具与路由。

### 服务

- 端口 1..65535；已在服务→错误。
- 只监听 `127.0.0.1:port`；读请求头超时 15s。
- 端点：
  - Streamable HTTP：`/mcp`
  - SSE：`/sse` 与 `/message`
  - `/healthz`
  - 上游 OAuth 回调：`/oauth/callback`
  - `/.well-known/oauth-protected-resource[/{path}]`（resource path 为 `mcp`、`sse`）
  - OAuth 模式另有：`/.well-known/oauth-authorization-server`、`/oauth/register`、
    `/oauth/authorize`、`/oauth/token`
- 失败→记 `"serving stopped: ..."`；成功→记 `"serving on <base>"`。
- 已服务时端口来自实际监听；`BaseURL()` 在未服务时用配置端口；
  `redirectURI()` = `BaseURL + "/oauth/callback"`；`Endpoints()` = `/mcp`、`/sse`、
  `/message`、`/healthz`。

### 停止

取得同步锁，关闭 listener，清空上游/状态/错误/路由与待处理授权，逐个关闭上游，
最多等 5 秒关闭；记 `"gateway stopped"`。

### 健康检查与调用

- `GET /healthz` → `{"status":"ok","tools":N}`。
- `CallTool(name, args)`：查路由后调用上游；未知工具→`unknown tool "x"`；
  所属服务器未连接→`server of tool "x" is not connected`。
- `Tools()` 按名称排序；schema 优先用原始 `inputSchema`，无效则用 `inputSchema` 的缩进 JSON。

### 上游

连接步骤：启动 client → `initialize`（最新协议版本，clientInfo
`{name: "mcp-gateway", version}`）→ `tools/list`。每一步失败先判断是否属于“需要登录”：
非 stdio、无静态 token header，且配置了 OAuth 或错误要求授权；否则把 stderr 附在错误后。

client 选择：

- stdio：子进程，环境 = 应用环境 + 配置项；PATH 自动补齐常见安装目录（`/opt/homebrew/bin`、
  `/usr/local/bin`、`~/.local/bin` 及系统目录），不含 `/` 的命令先在这些目录中解析。
- SSE：OAuth 时带 OAuth 配置，否则带配置 headers。
- HTTP：同上，使用 streamable HTTP。

`oauthFor` 条件：非 stdio，且（强制 OAuth、配置开 OAuth，或无静态 token header 且已登录）。

请求头：配置 headers + 静态 token。scheme 去空白后为空→裸 token，否则 `"scheme token"`；
token 覆盖同名手写 header。

OAuth 配置：已存的 client id/secret/issuer/auth method、redirect URI、PKCE、token store，
以及 30 秒超时的 HTTP client。

stderr 日志：最多 50 行，单行超过 512 字节截断并加 `"..."`；展示时按行拼接。

### 会话

- 记录：id、client、version、protocol、connected、last active、calls。
- 注册会话→记录时间；注销→记 `"agent disconnected: <name|id>"`。
- initialize 后首次拿到 client 名→记 `"agent connected: X"`。
- 每次 `tools/call` 更新 calls 与 last active。
- 列表按 connected 时间升序（先连接的在先）。

## 入站鉴权

自建 OAuth 授权服务器与入站 guard。

- scope `"mcp"`；授权码 TTL 5 分钟；resource paths 为 `mcp`、`sse`。
- guard：
  - 模式不需要 token→放行。
  - `Authorization: Bearer x`（scheme 大小写不敏感）等于期望 token（常量时间比较），
    或属于已签发 token→放行。
  - 否则 401，`WWW-Authenticate: Bearer resource_metadata="<base>/.well-known/oauth-protected-resource/<path>"`，
    body `{"error":"invalid_token","error_description":"this gateway requires a bearer token"}`。
- `AuthState`：模式、是否有 token、已签发数量、metadata URL、是否授权服务器。
- 生成 token；设置模式时：模式无效→错误；需要 token 且留空且没有已知 token→
  `<mode> mode needs a token`；非空→保存并缓存；切换模式保留旧 token。
- 吊销全部已签发 token。
- 受保护资源元数据（RFC 9728）：
  `{resource: resourceURL(path), resource_name: "MCP Gateway", bearer_methods_supported: ["header"], scopes_supported: ["mcp"]}`，
  OAuth 模式下加 `authorization_servers: [base]`。
- 授权服务器元数据（RFC 8414）：
  `{issuer, authorization_endpoint, token_endpoint, registration_endpoint,
  response_types_supported: ["code"],
  grant_types_supported: ["authorization_code", "refresh_token"],
  code_challenge_methods_supported: ["S256"],
  token_endpoint_auth_methods_supported: ["none"],
  scopes_supported: ["mcp"]}`。
- 注册：只接受 POST，body ≤64KB；需要 `client_name` 与 `redirect_uris`。
  - 没有 redirect→`invalid_redirect_uri` `"at least one redirect_uri is required"`；
  - 非 http/https 或没有 host→`invalid_redirect_uri` `<q> is not an http or https URL`；
  - 成功→201 `{client_id, client_name, redirect_uris, token_endpoint_auth_method: "none", grant_types, response_types}`，
    记 `"registered OAuth client <name|(unnamed)>"`。
- 授权：GET/POST。
  - `redirect_uri` 必须在 client 注册列表（否则 400 HTML 错误页）。
  - `response_type != code`→重定向 `unsupported_response_type`。
  - 缺 challenge 或 method 不是 S256→`invalid_request`
    `"PKCE with code_challenge_method=S256 is required"`。
  - GET→同意页（隐藏字段回 POST `/oauth/authorize`，文案
    `"Allow this client to use MCP Gateway?"`）。
  - POST→生成 code，302 回 `redirect_uri?code&state`。
- 换 token：POST。
  - `authorization_code`：先取后验（一次性），校验 client id、redirect URI、
    PKCE（SHA256 + base64url raw，常量时间）→签发 access 与 refresh，
    返回 `{access_token, token_type: "Bearer", expires_in, scope: "mcp", refresh_token}`。
  - `refresh_token`→续期。
  - 其他→`unsupported_grant_type`
    `"only authorization_code and refresh_token are supported"`。
  - 响应 `Cache-Control: no-store`。

## 令牌持久化

- access token 12 小时，refresh token 30 天。
- 文件 `<user data>/gateway-tokens.json`：
  `{access: {<sha256hex>: {client_id, scope, expires_at}}, refresh: {...},
  clients: {<id>: {redirect_uris, registered_at}}}`；键是 token 的 sha256，文件本身不泄权。
- 先写临时文件（0600）再原子 rename；坏文件忽略；读取时清理过期项。
- token 为 32 字节随机数的 base64url raw；授权码 TTL 5 分钟且只能使用一次。

## 上游 OAuth 流程

- 待处理授权 TTL 5 分钟；开始授权超时 60 秒。
- 开始前校验：
  - stdio 或带静态 token header→`"does not sign in with OAuth"`；
  - 未在服务→`"start the gateway first..."`；
  - 已连接且已登录→返回空 URL；
  - 需要认证时，若有 client id 直接授权，否则动态注册（clientName `"MCP Gateway"`）
    或提示手动填写 client id/secret。
- 生成 state 与 PKCE verifier，打开授权 URL，记
  `"waiting for sign-in in the browser"`，保存 client 凭据。
- 回调：错误、state、code、过期各有错误页文案
  （例如 `"This sign-in has expired, or was already completed..."`）；
  成功→保存 token、保存 client、标记已登录、记 `"signed in to X"`，
  成功页文案 `"You can close this tab and return to nanomcp."`，然后重连。
- 退出登录：删除 token、标记未登录、重连。
- 回调页配色：正常文字 `#111`，错误 `#b00020`，次要文字 `#555`。

## Registry（Market）

- 默认地址 `https://registry.modelcontextprotocol.io`；client 可注入
  `{base_url, http}`，测试可替换。
- 服务器字段：name、description、version、homepage、remotes（type/url）、
  packages（registry type/identifier/version/runtime hint/arguments/env）、updatedAt；
  `ShortName()` 取显示名。
- `GET /v0/servers?search=&cursor=&limit=`，`Accept: application/json`，20 秒超时；
  非 200→`"the registry answered <status>"`；只保留 `_meta...official.isLatest=true` 的条目。
- 包参数 = runtimeArgs + identifier + packageArgs。
- 安装优先：streamable-http remote → sse remote → package。
  包安装：npm→runtime hint 或 `npx`；pypi→runtime hint 或 `uvx`；oci→`docker run -i --rm`；
  其他不可安装。
- `EnvLines`：有默认值→`K=V`，必填→`K=`。

## 界面

- 窗口：macOS 隐藏系统标题栏，侧边栏与页面背景一直延伸到窗口顶边；
  左侧 54pt 条带留给交通灯，其空余处可拖动窗口、双击缩放。
  侧边栏标题行在条带下方开始。
- 关闭按钮隐藏窗口而不退出：窗口消失后 app 切为 accessory（无 Dock 图标、无自身菜单栏），
  菜单栏图标继续运行；从菜单栏打开窗口或再次启动 app（reopen）时切回 regular，
  Dock 图标随窗口一起回来。
- 侧边栏可收起为 64pt 宽的图标栏（方块 32pt）；收起时栏与页面同底色、
  不画分隔线，状态写回配置。

### Servers 页

- 页头：spinner（忙时）、Edit、Reconnect、Paste JSON…、Export…、Add server…。
  没有 Remove：删除在行的 … 菜单里，只对那一行生效。
- 空态：`"No servers yet"`。
- 工具栏：搜索框宽 280 + 摘要 + List/Grid 分段。摘要按 ready/needs-auth/error/disabled
  计数，用 `" · "` 连接。
- 过滤：Name/Alias/Transport/Command/URL，小写包含匹配。
- 行高 56：单击选中、双击编辑；头像、名称、详情、状态胶囊、transport 徽章、
  工具数（右对齐 54）；OAuth 服务器可 Connect/Disconnect，点击 Connect 后按钮显示
  Connecting 并暂时禁用，直到授权流程接手；启用开关。
- Grid：卡片 280×128，悬停上移 3pt；滚动区顶部留 4pt，抬起的卡片不会被上边缘裁掉。
- 详情：错误优先；stdio 显示 command + args，否则显示 URL；前缀
  `"Off · "`、`"Connecting · "`、`"Sign in required · "`。
  可登录条件：非 stdio、无 token header，且（OAuth、已登录或 needs-auth）。
- 新增默认：enabled、token header `Authorization`、scheme `Bearer`。
- 表单：
  - 名称、transport 分段；
  - stdio：Command、Arguments（每行一个）、Environment（`K=V`）；
  - 其他：URL、OAuth 开关（说明
    `"The gateway opens your browser and stores the token in the system keychain."`）、
    Client ID/secret、非新建时 “Sign in now”；
  - 非 OAuth：Token header、Token scheme、Token（密码框）；已有 token 时可 “Forget the
    saved token”；其他 headers；
  - Enabled；错误红字；Cancel/Save。
- 保存：校验→Upsert→EnsureAliases→保存；OAuth→保存 client 凭据，否则填了 token→保存上游 token；
  提示 `"X saved"` 并重新同步。
- 删除对话框：`"Remove “X”?"` /
  `"Its tools are withdrawn...forgotten."`；删除→退出登录 + 清 token + `"X removed"`。
- 登录：打开授权 URL；已登录提示 `"Already signed in"`，否则
  `"Finish signing in in your browser"`。
- 导入：JSON 示例占位；解析→导入→保存→摘要。

### Market 页

- 每页 30 条。状态：query、results、cursor、loading、searched、err、seq（防抖）、sel、list。
- 首次访问空查询自动搜索；输入后 400ms 防抖（用 seq 比对）。
- 行：头像、短名、描述、类型徽章（remote / 命令名 / manual）、版本；
  已安装→`"Added"`，不可安装→`"Manual"`，可安装→`"Add X"`。
- 摘要：`"N shown, more on the registry"` / `"N found"`。
- 搜索 30 秒超时；安装后 remote→URL（sse 或 http），本地→command/args/env。

### Routes 页

- 页头右侧 `"N connected"`。
- 空态：`"No agents connected"` + Open Settings。
- 行高 56：头像（client 或 id）、版本、等宽 10px id、protocol 徽章、
  调用数（`"no calls yet"` / `"1 call"` / `"N calls"`）、
  `"connected " + relativeTime`（右对齐 150）。
- `relativeTime`：<1 分钟 `"just now"`，<1 小时 `"Nm ago"`，<24 小时 `"Nh ago"`，
  否则 `"Nd ago"`。

### Tools 页

- 过滤 Name/ServerName/Description。
- 空态：`"No tools yet"` / `"Connect a server on the Servers page…"` + `"Go to Servers"`。
- 过滤后为空：`"No tools match"` / `"Nothing matches %q."` + `"Clear the filter"`。
- 表格列：Tool 200、Server 110、Description；选中行的次要列用强调色。
- 详情（宽 380）：名称、`"%s · %s at %s"`（server、upstream、transport）、描述、
  复制名称与 schema、输入 schema（空→`"No parameters."`）、
  测试调用（JSON 文本区，占位 `{"path": "/tmp"}`）、`"Calling…"`、`"Call tool"`、
  清除结果；结果错误显示为红色。

### Client access 页

排在 Built-in tools 与 Settings 之间（⌘6）；页头 `Client access`，副标题
"Which servers each client may use, and which it is kept away from."。

- 说明卡：开关关掉即把该服务器从该客户端拿走（不提供工具、调用被拒、网关自己的
  服务器列表也不点名）；还没有任何客户端时补一句
  "No client has connected yet. Name one below to restrict it before it does."。
- 每个已知客户端一张卡（规则里点名的 + 连接过的，按名字去重）：shield 徽章、名字、
  折叠箭头；折叠时名字行右侧显示 "N of M servers allowed" 摘要，点名字所在行即
  展开/收起它的服务器列表。展开后每台服务器一行开关（开=可用）；有规则时名字行右侧
  有 `Forget`（删掉它的全部规则；它在折叠区之外，忘记不会顺带折叠）。切换开关后保存、
  通知客户端重列工具，并记活动
  "<client> can no longer use <server>" / "<client> can use <server> again"。
  卡片默认折叠；展开状态只记在 `AccessUi.opened`（会话内，不写配置）。
- 只列**已启用**的服务器：在 Servers 里关掉的服务器对谁都不提供工具，这里再给一个开关
  也改不了什么，所以不画这一行；摘要里的 M 也是已启用的台数。它已有的规则不会被删，
  服务器重新打开后那一行连同规则一起回来。一台都没开时，展开的卡片显示
  "No server is switched on, so there is nothing to keep this client off."（与
  "No servers are configured yet." 区分开）；内置工具四个档位的开关不受影响。
- 服务器行之后是内置工具的四个档位，各一行开关（档位名 + 右侧 `Built-in tools` 标注）：
  开关默认全关（该客户端的规则里没写这一档）；打开即把该档位 id（`builtin:<tier>`）加进它的允许名单，
  关掉即从名单里去掉，名单空了且没有 `denied` 时整条规则被删掉。活动文案与服务器同形，
  主体写成 `Built-in tools: <档位>`：打开是 "<client> can now use Built-in tools: Read"，
  关掉是 "<client> can no longer use Built-in tools: Read"。
  说明卡补一句：某档位只在该客户端这里打开、且 Built-in tools 里也开着时，才提供给该客户端。
- 最后一张卡是命名 combobox：`Client name` 输入框（占位 `codex`）+ 右侧 28×28 箭头按钮，
  打开后列出连接过的客户端（按名字去重），随输入内容不区分大小写做子串过滤；点一行即
  把名字填进输入框、收起列表并展开该客户端的卡片。按钮文案随名字是否已列出变化：未列出
  为 `Add client`（点名尚未连接的客户端，成功后展开它的开关），已列出为 `Show client`
  （只展开它的卡片）；空名不可用。操作按钮靠卡片右边缘，与输入框和箭头分开。没有任何客户端连接过时列表里显示
  "No client has connected yet, so there is nothing to pick from."，过滤后无匹配显示
  "No connected client matches what you typed."。提示这是开关不是安全边界。

### Built-in tools 页

排在 Tools 与 Client access 之间（⌘5）；页头 `Built-in tools`，副标题
"The tools this gateway serves itself, so an agent can work on this machine."。

- 说明卡：开关打开后，这一档的工具才可能被提供；具体给谁由 Client access 决定（每个客户端的
  档位开关默认全关，要单独打开），且不限制能访问的文件或目录；关掉即收回，客户端再调用会被拒绝。
- 四张卡各对应一个档位（Read / Write / Run commands / Run shell scripts）：徽章、标题、
  一句说明、右侧开关；卡内列出该档位的工具名（`gateway__<name>`）与描述——开关关着时也列，
  让用户在看到清单的前提下做决定。
- 切换开关后保存、通知客户端重列工具，并记活动
  "<档位> tools are on" / "<档位> tools are off"。

### Settings 页

五张卡（Startup 只有 macOS 有）：

- Callers：Off/Token/Token + OAuth 分段与说明文案；需要 token 时显示只读 token、
  `"Send it as: Authorization: Bearer <token>"`、复制、重新生成；授权服务器时显示
  discovery URL、已签发数量、全部吊销。
- Serve：端口 1..65535、保存、启动/停止、状态胶囊；启动时忙提示
  `"Starting the gateway…"`。
- Startup（仅 macOS）：Open at login 开关。开→在 `~/Library/LaunchAgents/` 写
  `com.justrach.nanomcp.plist`（`RunAtLoad`、`LimitLoadToSessionType=Aqua`，程序为当前
  可执行文件的绝对路径，先写临时文件再 rename）；关→删除该文件。开关状态以文件是否存在
  为准，所以在别处关掉的登录项不会被界面报成开。
- Endpoints：`/mcp`、`/sse`、`/message`、`/healthz` 及复制；
  客户端配置 `{"mcpServers":{"gateway":{"url":BaseURL + "/mcp"}}}`。
- Activity：最近 100 条事件倒序，时间 `15:04:05` 等宽；错误红字。

### 菜单栏

- 托盘图标为模板闪电图；菜单 Open nanomcp、Show Routes、Quit。
- 标题显示已连接 agent 数；提示文字带 `"MCP Gateway · "` 与服务器摘要。
- 面板 360×480，tabs Servers/Routes；行高 40；点击行打开对应页面。

### UI kit

- lucide 风格线性图标：servers、tools、sliders、zap、shield、globe、activity、store、
  routes、chevrons。
- 状态胶囊：ready→成功色、connecting→警告色、needs-auth→强调色、error→危险色、
  其他→次要色；开/关状态用成功/次要色。
- 阴影按背景亮度：Rec601 luma < 0.5→alpha 0.4，否则 0.05。
- 卡片：圆角 12、内边距 18、间距 12、边框 + 阴影，图标 + 标题 + 内容。

## 测试

- 全部测试在进程内运行；UI 用 `ui.Tester` 离屏驱动 1080×740 窗口。
- 每个测试自建 gateway 与内存凭据库，不开窗口；registry 与“打开浏览器”可注入 stub。
- 用户目录用临时目录隔离；测试不写临时目录之外，不碰剪贴板。
- 客户端限制：`access.zig` 单元测试、配置往返、端点端到端（真实 HTTP + 独立会话号）、
  Client access 页 UI 测试。
- 内置工具：契约与参数校验（`builtin_api.zig`）、档位与分发（`builtin.zig`）、
  各处理器模块的内联测试、端点端到端（真实 HTTP）、Built-in tools 页 UI 测试。
- 按客户端拒掉某一档：`builtin.zig` 单元测试、端点端到端（两个会话对比）、
  Client access 页的档位开关 UI 测试。
- 断言覆盖：空态文案、开关语义、过滤、表单校验、导入与导出、令牌轮换、快捷键提示、
  颜色（状态胶囊/状态点/卡片悬停与阴影）、减少动效时仍能换页、桌面字号与对比度偏好。

## 主题

- Colors：sidebar、picked、on_picked、page、card、border、well、empty、separator、text、
  secondary、tertiary、accent、stripe、selection、on_selection、marked、control、
  control_on、hover、user、system、fast、frugal、gray、blue、green、red、orange、teal、
  purple、yellow。
- Codegraff 配色：暗色背景 `#16140f`、amber `#e8a33d`；亮色背景 `#faf8f3`、amber `#c77d20`。
- 字体 Geist，等宽 JetBrains Mono；`accent_text = on_picked`；danger 红、success 绿。
- 窗口主题跟随系统深浅色；测试可显式传 `theme.ui(false/true)`。

## 并发与生命周期

- 网络调用与握手不阻塞界面：`startAsync/syncAsync/reconnectAsync` 在分离线程里跑
  `sync/reconnect`，用 `sync_mu` 串行；界面只读快照。
- `Session` 的调用默认 30 秒超时；`await` 等到 deadline，超时→`error.TimedOut`；
  `deinit` 先置 closed 并广播，再 join 所有等待者，最后释放待处理表。
- 关闭顺序：`setClosing()`（sync/reconnect 拿到 `sync_mu` 后先查 `closing`，连接循环
  逐个检查）→ `wakeWaiters()`（对每个上游 `markClosed`，等待中的调用立即
  `error.Closed`）→ 取 `sync_mu`。
- `Gateway.deinit() bool`：用 `tryLock` 自旋最多 2 秒；拿不到（还有未注册的 in-flight
  连接）就整体交给进程退出回收并返回 false，`state.deinit` 据此跳过销毁。
  deinit 内含 listener 拆除（关闭全部会话 + 停止 + 销毁）。
- 配置内存由 `cfg_arena` 统一管理：`config.load` 与所有配置变更都从它分配，退出时一次
  `deinit`；保存表单等把字符串原样存入传入的 allocator，因此调用处必须传 `cfgAlloc()`。
