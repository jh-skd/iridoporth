# Changelog

按 commit hash 倒序记录对外用法、配置、行为变更与重要限制（首个 tag 前无发布段）。

## `f15811c`

- `.github/workflows/ci.yml` 新增 `workflow_call` 复用入口，供发布流程在推送镜像前强制执行全量 `zig build check`
- `.github/workflows/container.yml` 升级为单架构 `linux/amd64` GHCR 发布工作流：仅 `v*` tag 在 `ci.yml` 门禁与只读冒烟通过后推送 `ghcr.io/jh-skd/iridoporth`（`{{version}}`、`{{major}}.{{minor}}`、`latest`，预发布跳过浮动标签）；校验非空 SemVer 标签防呆；仅 `main` 写入 `type=gha` Buildx 缓存避免 tag 死缓存；`on.push.paths` 纳入自身并要求后续新增运维侧文件同步覆盖冒烟

## `8941ada`

- 新增两层克制 GitHub Actions CI：`.github/workflows/ci.yml`（`push` `main` + 手动触发，使用 `mlugg/setup-zig@v2` 与 `oven-sh/setup-bun@v2` 读取仓内版本 SSOT，执行 `zig build setup`、`zig build check` 及 `x86_64`/`aarch64-linux-musl` 静态交叉编译验证）与 `.github/workflows/container.yml`（`v*` tag、容器配方路径变更及手动触发，执行多阶段镜像构建与只读容器 `/healthz`、`/`、`/api/nonexistent` 冒烟）

## `b7c9695`

- 新增 `.bun-version`（锁定 `1.4.5`）与最小 Podman / Docker 通用 `compose.yaml`（`127.0.0.1:8080:8080`、`read_only: true`、`cap_drop: [ALL]`、`no-new-privileges:true`）
- `Dockerfile` 升级为标准 OCI 三阶段并行构建：`web-builder`（`docker.io/oven/bun:1.4.5-slim`，含 `.webp` Git LFS 指针防呆校验）+ `server-builder`（`docker.io/library/alpine:3.25` 调用 `zig build build:server`）→ `FROM scratch` 只读 `/srv/www` 与 `/data`
- 修复 `.dockerignore` 漏忽略 `web/node_modules` 的问题（改为 `**/node_modules`），并补充忽略 `web/.vitest-cache`、`web/coverage`、`compose.yaml`、`.github`、`.bun-version`

## `7df8e7c`

- `lefthook.yml` 升级为双层门禁：保留 `conventional-commit` 与 `private-paths`，`pre-commit` 补齐 `lfs-pointers` 与按路径 `glob` 触发的 `zig build lint:server` / `zig build lint:web`；新增 `pre-push` 调用 `zig build check`（依托 `lefthook` 原生托管 `git lfs pre-push`）

## `b81579a`

- **破坏性变更**：`build.zig` 重构为顶层动词 + `:` 作用域 DAG（`build:server`/`build:web`、`setup`、`fmt`、`lint`、`test`、`check`、`dev`、`run`）；默认 `zig build` 改为前后端全量构建（纯后端构建请使用 `zig build build:server`）；`zig build run` 改为全量构建后按 `.env` 单进程托管 `web/dist`（裸启动可直接运行 `./zig-out/bin/iridoporth`）
- 移除 `scripts/dev.sh`，新增零依赖 `scripts/dev.ts` 与 `scripts/dev.test.ts`（挂入 `test:scripts` 与 `check`），支持双进程联退与信号优雅停机；`web/vite.config.ts` 新增 `/healthz` 与 `/api` 开发代理

## `ef334fa`

- 新增 `.gitattributes` 追踪 `*.webp` 走 Git LFS，并新增 `web/` v0.1.0 前端工程与治理基线（Vite + React 19 + TypeScript + Tailwind CSS v4 + `radix-ui` / `cva` / `clsx` / `tailwind-merge` + Biome `2.6.11` + Vitest）：提供单一验证命令 `cd web && bun run check`（`tsc --noEmit` + `biome check` + `vitest run` + `vite build`），通过 `@theme { --color-*: initial; }` 编译期禁用字面色板、`noRestrictedImports` 封禁业务层直调 `radix-ui`、`assetsInlineLimit: 0` 与魔数单测防止 LFS 指针静默内联、关闭生产 sourcemap
- 新增中英双语（`en` / `zh-CN`，`satisfies` 编译期防漏译）、明暗双风格（静态 `<meta name="color-scheme" content="light dark">` + `data-theme` 智能两态切换 + 跨标签同步 + 外置 `/theme-init.js` 满足后端 `script-src 'self'` CSP），以及单 DOM 响应式顶栏 `AppShell`（含 Skip link、可扩展导航位且无空 `<nav>`）与极简 404 页
- 新增四时段舷窗 Home 落地页（晨曦/白昼/黄昏/夜空 WebP、加载前渐变占位、桌面精细指针 `rAF` 光学视差与高光、完整 `prefers-reduced-motion` 支持、可选中标题与中英副标题），显式去掉机舱氛围光晕与 Blog / Gallery 占位页；本周期未改动 `build.zig`、`Dockerfile`、`scripts/dev.sh` 与 `lefthook.yml`

## `4190002`

- 新增 `scripts/fetch-zig.sh` 并更新 `.dockerignore`（放行该脚本）：按 Zig 官方社区镜像流程随机轮询 `community-mirrors.txt`（附带 `?source=iridoporth-docker`），强制执行 `minisign` 公钥验签与 trusted comment `file:` 防降级校验，失败后回退 `ziglang.org`（同校验）
- `Dockerfile` 构建阶段升级为全限定 `docker.io/library/alpine:3.25` 并调用 `scripts/fetch-zig.sh`；运行阶段 `/srv/www` 与 `/data` 收紧为 `0:0` 只读目录（`0755`），移除 `--chown=65532:65532`

## `7bc01b0`

- 修复 `pkg/irid/compat/io_deadline.zig` 在 `linux-musl` 无 libc 目标下 `sendmsg` 返回值类型不兼容问题（支持静态 `aarch64-linux-musl` / `x86_64-linux-musl` 交叉编译）

## `bcaf7cb`

- 新增 `.env.example`、`scripts/dev.sh`（本地直启，无 `./web/dist` 时默认关闭静态托管）、`.dockerignore` 与后端两阶段 `Dockerfile`（`alpine:3.21` 按 `BUILDARCH` 拉取 Zig `0.17.1` 并以 `ReleaseSafe` 编译至 `FROM scratch`，非 root UID `65532`，暴露 `8080` 并预留 `/srv/www` 与 `/data`）

## `6420efe`

- 新增 `build.zig.zon`（零依赖）并扩展 `build.zig`：构建 `iridoporth` 可执行文件，新增 `run` 与 `check`（`zig fmt --check` + Debug/ReleaseFast 单测 + 安装构建）门禁
- 新增 `server/` 业务服务：基于 `Init.Minimal` 与受限 `std.Io.Threaded`（512 KiB 栈、有界并发），支持 4 个环境变量（`IRIDOPORTH_ADDR`、`IRIDOPORTH_STATIC_DIR`、`IRIDOPORTH_MAX_CONNS`、`IRIDOPORTH_LOG_LEVEL`，仅环境变量 > 默认值，空 `IRIDOPORTH_STATIC_DIR` 关闭静态托管，非空缺失目录启动即失败）
- 新增 `GET`/`HEAD /healthz`（`200` JSON `no-store`，2xx/3xx 日志降级为 `debug`）、`AssetStore` 静态 MIME 白名单（排除 `.map`）、分级缓存（`/assets/` `immutable`、其余 `no-cache`）、CSP 安全头、`/api` 与非法路径 SPA fallback 屏蔽、运行期分级 stderr 日志及 `SIGINT`/`SIGTERM` 优雅停机

## `d62502b`

- `irid.AssetStore` 公开 `tryServeSpaFallback`（与 `tryServePath` 对称），供调用方在回退前自定义路径拦截

## `c697bdf`

- `Server` 新增 `ConfigError.InvalidConfig` 校验与 `read_body_timeout_ms`（默认 `15_000`）；写超时改为首写懒激活以避开慢 handler 计算耗时
- `Server` 停机改用单一 `ShutdownSignal` 状态与 `active_connections` + `drained_event`（满载 `concurrent_limit == max_connections` 时不再跳过宽限期），移除 `ShutdownCloseWriter`
- `Server` 与 `testing.perform` 统一作为错误传播最终边界：取消/断连不再误发 `200 OK`；`testing.TestResponse` 补充 `headers_sent` 与 `err`

## `3cef630`

- `Router` 新增顶层 `useFallback(mw)` 责任链（仅在 `.not_found` 时按 `global -> fallback -> not_found` 执行）；`CompiledRouter.serveRequest` 改为 `anyerror!void` 传播错误
- `middleware.recoveryWith` 重抛 `Canceled` / `BrokenPipe` / `ConnectionResetByPeer` / `WriteFailed`；`middleware.logger` 的 `LogEntry` 新增 `err` 并捕获重抛下游错误
- `AssetIndex.build` 打开 `root_path` 自身改为允许符号链接（内部子目录与文件仍严格禁用 `follow_symlinks = false`）；`AssetStore` 新增 `tryServePath`、`serveWildcard`、`serveMiddleware` 与 `spaFallbackMiddleware`，修复未命中路径误返 `405`

## `b9d057f`

- `Response` 新增 `appendHeader` 与全构建模式 `HeadersAlreadySent` 防护，并支持直接注入只读 `shutdown_signal` 在 `sendHead` 写出 `connection: close`
- `Next` 补充只读 `allocator()`；`bind` / `bindMiddleware` 明确 `LIFETIME` 显式生命周期注释
- `Request.body_state`、`ShutdownSignal.state` 与 `compat/http_write.Framing` 收敛冗余 bool 标志；`DeadlineWriter` 支持 `armLazyTimeoutMs`

## `108f4ff`

- 新增 `Server` 运行时（`ServerConfig`）：基于 `Io.Semaphore`（`accept` 前背压）与 `Io.Group.concurrent` 提供有界并发；按连接复用 `ArenaAllocator`（`arena_retain_limit`）；对超大头、畸形请求与未知 `Expect` 返回 `431` / `400` / `417` 并关闭连接；`shutdown()` 经 shutdown pipe 即时唤醒空闲 keep-alive 连接并在 `shutdown_grace_ms` 内等待或取消在途任务
- 新增无网络进程内测试驱动 `testing.perform`，支持直接驱动 `CompiledRouter` 并校验状态码、响应头、正文与 keep-alive

## `ebb73ec`

- 新增非泛型 `Router`（初始零中间件）与 `CompiledRouter.match` 纯查询；通过 `RouterOptions` 显式暴露并可覆盖 `defaults.notFound` / `defaults.methodNotAllowed`；`404`/`405` 统一经过全局中间件，`405` 预填确定序 RFC 9110 `Allow` 头，自动将 `HEAD` 派发至 `GET`
- 新增按需装配工具中间件 `middleware`：`recovery`（`500` 安全兜底，不暴露内部错误名）、`logger`（读 body 前栈上快照并转义截断路径）、`securityHeaders`（默认 `nosniff`、`strict-origin-when-cross-origin`、`DENY`）
- 新增静态托管 `static`（`AssetIndex` / `AssetStore`）：预索引跳过符号链接，流式读取启用 `follow_symlinks = false` 与 `resolve_beneath = true`；仅索引命中调用方 `MimeTable` 白名单的文件；支持 `CacheRule` 最长前缀匹配、强 `ETag`/`304`、双内存阈值流式回退、基于 `Accept: text/html` 的 `serveSpaFallback`，以及短锁引用计数原子热切换

## `d36e4b0`

- 新增非泛型 `Handler`、`Middleware`、`Next` 与编译期校验绑定工具 `handler` / `bind` / `middleware` / `bindMiddleware`（强制指针参数与 const 安全，按签名显式透传 `arena`）
- 新增 `Request` / `Response` 并通过 `compat/http_write.zig` 自控 HTTP/1.x 响应序列化：全构建模式（含 Release）校验响应头、大小写无关惰性 `Expect: 100-continue`、合规 `204`/`304`/`HEAD` 语义与有界 keep-alive 排空；沿用 `std.http` 读取 body 后请求头切片失效契约

## `0076911`

- 新增 `build.zig` 注册仓内 `irid` 模块与 `zig build test` 入口
- 新增协议值类型与空默认白名单：`header.HeaderList`（全构建模式 RFC 9110 校验）、`path`（`Params`、`splitTarget`、`normalizeStaticPath`）与 `mime.MimeTable`（默认空表，零内置映射与黑名单）
- 新增 `compat/io_deadline.zig`（`ShutdownSignal`、`DeadlineReader`、`DeadlineWriter`）：提供绝对 deadline 读写超时与停机唤醒；**限制**：受 Zig `0.17.1` 上游 `Io.Batch` 与 `netWritePosix` 实现限制，当前超时驱动仅支持 POSIX `Io.Threaded`
