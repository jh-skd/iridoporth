# Changelog

按 tag 倒序记录对外用法、配置、行为变更与重要限制。

## v0.1.0 (2026-12-22)

### 核心能力

- 后端服务与零依赖 HTTP/1.x 基座 `irid`（Zig `0.17.1`）：路由、中间件、静态 MIME 白名单（排除 `.map`）、分级缓存（`/assets/` `immutable`、其余 `no-cache`）、强 ETag / `304`、CSP 与安全响应头、有界并发、绝对 deadline 读写超时、`GET`/`HEAD /healthz`、`IRIDOPORTH_*` 环境变量配置（`IRIDOPORTH_ADDR`、`IRIDOPORTH_STATIC_DIR`、`IRIDOPORTH_MAX_CONNS`、`IRIDOPORTH_LOG_LEVEL`）及 `SIGINT`/`SIGTERM` 优雅停机。
- 前端应用与视觉框架（Vite + React 19 + TypeScript + Tailwind CSS v4）：中英双语（`en` / `zh-CN`）、明暗双主题切换（外置 `/theme-init.js` 满足 `script-src 'self'` CSP 与跨标签同步）、可扩展单 DOM 响应式顶栏 `AppShell`、四时段舷窗 Home 落地页（天空 `.webp` 经 Git LFS 托管）与极简 404 页。

### 部署与工程化

- 统一 `build.zig` 动词 + `:` 作用域 DAG（`build:server`/`build:web`、`setup`、`fmt`、`lint`、`test`、`check`、`dev`、`run`）与零依赖 `scripts/dev.ts` 双进程开发编排。
- 三阶段并行 `Dockerfile`（Zig 社区镜像与 `minisign` 验签、Git LFS 指针防呆）构建至只读非 root `scratch` 镜像，配套最小 `compose.yaml` 与 `.env.example`。
- 双层 `lefthook` 门禁与 GitHub Actions `ci.yml` / `container.yml`：`v*` tag 在全量 `zig build check` 与只读容器冒烟通过后，自动推送单架构 `linux/amd64` 镜像至 `ghcr.io/jh-skd/iridoporth`（`{{version}}`、`{{major}}.{{minor}}`、`latest`，预发布跳过浮动标签）。
- 新增 MIT [`LICENSE`](LICENSE) 与用户向 [`README.md`](README.md)。

### 已知限制

- 受 Zig `0.17.1` 上游 `Io.Batch` 与 `netWritePosix` 实现限制，`pkg/irid` 超时驱动当前仅支持 POSIX `Io.Threaded`。
- GHCR 自动发布镜像当前仅提供 `linux/amd64` 架构。
