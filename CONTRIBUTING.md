# Contributing

## 项目概览

### 技术栈与架构边界

- 后端基座：Zig `0.17.1` 零依赖模块 `pkg/irid/`（仅基于 `std`，核心与驱动解耦，上游兼容绕路集中隔离于 `pkg/irid/compat/`）
- 业务服务：`server/` 通过 `@import("irid")` 装配路由、静态加固策略、环境配置、运行期日志与信号停机
- 前端应用：`web/` 采用 Vite + React + TypeScript + Tailwind CSS v4 + shadcn/ui 架构（`radix-ui` + `cva` + `clsx` + `tailwind-merge`）与 Biome 治理基线；业务层禁止直调 `radix-ui`，设计令牌收口于 `web/src/styles/tokens.css`

### 工具链要求

- Zig `0.17.1`
- Bun（版本锁定于 `.bun-version`）
- `lefthook`
- Podman / Docker（仅容器构建与运行）

### 顶层目录职责

- `build.zig` / `build.zig.zon`：唯一构建与验证入口（顶层动词 + `:` 作用域 DAG），零三方 Zig 依赖
- `.bun-version`：Bun 版本唯一事实来源（供 CI 与本地版本管理工具读取）
- `pkg/irid/`：零依赖 HTTP/1.x 基座（核心、兜底、中间件、静态托管、测试驱动与 `compat/` 上游绕路）
- `server/`：`iridoporth` 业务服务入口（`main`、`config`、`logging`、`app`、`signal`、`handlers/`）
- `web/`：前端应用、设计系统原语（`src/design-system/`）、双语/主题状态与校验门禁（天空 `.webp` 经 `.gitattributes` 走 Git LFS）
- `scripts/dev.ts` / `scripts/dev.test.ts`：零依赖双进程开发与单进程生产形态运行编排器及单测
- `scripts/fetch-zig.sh`：容器构建用 Zig 社区镜像拉取与 `minisign` 验签脚本
- `Dockerfile` / `.dockerignore` / `compose.yaml`：Podman / Docker 兼容三阶段并行构建至 `scratch`（含 LFS 指针防呆）与最小只读运行编排
- `.github/workflows/`：`ci.yml`（快速门禁 + `linux-musl` 交叉编译）与 `container.yml`（容器构建与只读冒烟）
- `.env.example`：服务端环境变量配置模板
- `docs/`：常驻架构与专题文档

## 开发验证

首次克隆后安装依赖与本地 Git 钩子（`pre-commit` 执行卫生检查与分域 `lint:*`，`pre-push` 托管 `git-lfs` 并执行 `zig build check`）：

```sh
zig build setup
lefthook install
```

常用工程指令（支持按 `:server` / `:web` / `:scripts` 单独调用，完整列表见 `zig build --help`）：

```sh
zig build dev              # 双进程热更新开发（后端自动禁静态托管，Vite 代理 /healthz 与 /api）
zig build run              # 全量构建后按 .env 单进程托管真实 web/dist
zig build                  # 前后端全量构建（单独编译后端用 zig build build:server）
zig build fmt              # 全仓格式化（fmt:server / fmt:web）
zig build lint             # 全仓静态校验（lint:server / lint:web）
zig build test             # 全仓单测（test:server / test:web / test:scripts）
zig build check            # 全仓验收门禁（check:server + check:web + test:scripts）
lefthook validate
lefthook run pre-commit
```

容器一键构建与只读启动（兼容 Docker Compose）：

```sh
podman compose up --build
```

## 文档索引

- [AGENTS.md](AGENTS.md)：仓库 AI 治理、文档结构与 Git 规范
- [ROADMAP.md](ROADMAP.md)：项目里程碑与验收标准真相源
- [CHANGELOG.md](CHANGELOG.md)：对外用法、配置、行为变更与限制记录
- [docs/irid.md](docs/irid.md)：`irid` 轻量 HTTP 基座架构原则、能力契约与边界
- [docs/irid_refactor_memo.md](docs/irid_refactor_memo.md)：`irid` 后续重构备忘（仅在用户明确要求时查阅，常规任务无需读取）
