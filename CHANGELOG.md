# Changelog

按 tag 倒序记录对外用法、配置、行为变更与重要限制。

## `8a21e75`

- CI 全量迁至 Codeberg Actions（[`.forgejo/workflows/`](.forgejo/workflows/)），移除 `.github/workflows/`；常规校验运行于自建 `arm64-node22`，容器冒烟与发布运行于 `arm64-podman`（Buildah/Podman 原生构建 `linux/amd64,linux/arm64`，冒烟改用临时回环端口）。
- **破坏性变更**：发布镜像仓库与 [`deploy/quadlet/iridoporth.container`](deploy/quadlet/iridoporth.container) 从 `ghcr.io/jh-skd/iridoporth` 切换为 `quay.io/jh-skd/iridoporth`（需配置 `QUAY_USERNAME` / `QUAY_PASSWORD`）；`.dockerignore` 改为忽略 `.forgejo`。

## `be86897`

- 拆分 `.github/workflows/container.yml` 为 [`container-smoke.yml`](.github/workflows/container-smoke.yml)（`main` 容器/部署路径只读冒烟与双架构缓存刷新，仅 `contents: read`）与 [`container-publish.yml`](.github/workflows/container-publish.yml)（仅 `v*` tag 触发，前置调用 `container-smoke.yml` 后推送双架构镜像至 GHCR，独占 `packages: write`）；`ci.yml` 移除 `workflow_call`，发版不再重跑日常 CI。

## `3e278d1`

- **破坏性变更**：移除 `compose.yaml`，新增 [`deploy/quadlet/iridoporth.container`](deploy/quadlet/iridoporth.container) 作为唯一的 Podman 5 / `systemd` 部署配方（追踪 `ghcr.io/jh-skd/iridoporth:0.1`、`AutoUpdate=registry`、只读根文件系统、`DropCapability=ALL`、`NoNewPrivileges=true`、监听 `127.0.0.1:8080:8080`）。
- `.github/workflows/container.yml` 的 `on.push.paths` 切换为 `deploy/quadlet/iridoporth.container` 并新增 Quadlet 单元静态校验；`.dockerignore` 改为忽略 `deploy`。

## v0.1.0 (2026-12-22)

### 核心能力

- 后端服务与零依赖 HTTP/1.x 基座 `irid`（Zig `0.17.1`）：路由、中间件、静态 MIME 白名单（排除 `.map`）、分级缓存（`/assets/` `immutable`、其余 `no-cache`）、强 ETag / `304`、CSP 与安全响应头、有界并发、绝对 deadline 读写超时、`GET`/`HEAD /healthz`、`IRIDOPORTH_*` 环境变量配置（`IRIDOPORTH_ADDR`、`IRIDOPORTH_STATIC_DIR`、`IRIDOPORTH_MAX_CONNS`、`IRIDOPORTH_LOG_LEVEL`）及 `SIGINT`/`SIGTERM` 优雅停机。
- 前端应用与视觉框架（Vite + React 19 + TypeScript + Tailwind CSS v4）：中英双语（`en` / `zh-CN`）、明暗双主题切换（外置 `/theme-init.js` 满足 `script-src 'self'` CSP 与跨标签同步）、可扩展单 DOM 响应式顶栏 `AppShell`、四时段舷窗 Home 落地页（天空 `.webp` 经 Git LFS 托管）与极简 404 页。

### 部署与工程化

- 统一 `build.zig` 动词 + `:` 作用域 DAG（`build:server`/`build:web`、`setup`、`fmt`、`lint`、`test`、`check`、`dev`、`run`）与零依赖 `scripts/dev.ts` 双进程开发编排。
- 三阶段并行 `Dockerfile`（Zig 社区镜像与 `minisign` 验签、Git LFS 指针防呆）构建至只读非 root `scratch` 镜像，配套最小 `compose.yaml` 与 `.env.example`。
- 双层 `lefthook` 门禁与 GitHub Actions `ci.yml` / `container.yml`：`v*` tag 在全量 `zig build check` 与只读容器冒烟通过后，自动推送 `linux/amd64` 与 `linux/arm64` 双架构镜像至 `ghcr.io/jh-skd/iridoporth`（`{{version}}`、`{{major}}.{{minor}}`、`latest`，预发布跳过浮动标签）。
- 新增 MIT [`LICENSE`](LICENSE) 与用户向 [`README.md`](README.md)。

### 已知限制

- 受 Zig `0.17.1` 上游 `Io.Batch` 与 `netWritePosix` 实现限制，`pkg/irid` 超时驱动当前仅支持 POSIX `Io.Threaded`。
