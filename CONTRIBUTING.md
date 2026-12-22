# Contributing

## 项目概览

### 技术栈与架构边界

- 后端基座：Zig `0.17.1` 零依赖模块 `pkg/irid/`（仅基于 `std`，核心与驱动解耦，上游兼容绕路集中隔离于 `pkg/irid/compat/`）
- 业务服务：`server/` 通过 `@import("irid")` 装配路由、静态加固策略、环境配置、运行期日志与信号停机
- 前端应用：`web/` 采用 Vite + React + TypeScript + Tailwind CSS v4 + shadcn/ui 架构（`radix-ui` + `cva` + `clsx` + `tailwind-merge`）与 Biome 治理基线；业务层禁止直调 `radix-ui`，设计令牌收口于 `web/src/styles/tokens.css`

### 工具链要求

- Zig `0.17.1`
- Bun
- `lefthook`
- Docker（仅容器构建验证）

### 顶层目录职责

- `build.zig` / `build.zig.zon`：唯一构建与验证入口（`zig build` / `run` / `test` / `check`），零三方 Zig 依赖
- `pkg/irid/`：零依赖 HTTP/1.x 基座（核心、兜底、中间件、静态托管、测试驱动与 `compat/` 上游绕路）
- `server/`：`iridoporth` 业务服务入口（`main`、`config`、`logging`、`app`、`signal`、`handlers/`）
- `web/`：前端应用、设计系统原语（`src/design-system/`）、双语/主题状态与校验门禁（天空 `.webp` 经 `.gitattributes` 走 Git LFS）
- `scripts/dev.sh`：本地后端直启脚本（前端工作区补齐后扩展为双进程）
- `scripts/fetch-zig.sh`：容器构建用 Zig 社区镜像拉取与 `minisign` 验签脚本
- `Dockerfile` / `.dockerignore`：后端静态 `linux-musl` `scratch` 打包（前端补齐后扩展为多阶段）
- `.env.example`：服务端环境变量配置模板
- `docs/`：常驻架构与专题文档

## 开发验证

首次克隆后安装本地 Git 钩子：

```sh
lefthook install
```

验证门禁（`zig build check` 含格式校验、Debug/ReleaseFast 单测与构建；`cd web && bun run check` 含类型检查、Biome、Vitest 与生产构建）：

```sh
zig build check
cd web && bun run check
lefthook validate
lefthook run pre-commit
```

本地启动后端（当前无 `web/dist` 时自动关闭静态托管）：

```sh
./scripts/dev.sh
```

## 文档索引

- [AGENTS.md](AGENTS.md)：仓库 AI 治理、文档结构与 Git 规范
- [ROADMAP.md](ROADMAP.md)：项目里程碑与验收标准真相源
- [CHANGELOG.md](CHANGELOG.md)：对外用法、配置、行为变更与限制记录
- [docs/irid.md](docs/irid.md)：`irid` 轻量 HTTP 基座架构原则、能力契约与边界
- [docs/irid_refactor_memo.md](docs/irid_refactor_memo.md)：`irid` 后续重构备忘（仅在用户明确要求时查阅，常规任务无需读取）
