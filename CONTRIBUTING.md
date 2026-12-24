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
- `Dockerfile` / `.dockerignore`：Podman / Docker 兼容三阶段并行构建至 `scratch`（含 LFS 指针防呆）
- `deploy/quadlet/`：Podman 5 Quadlet 生产常驻单元（`iridoporth.container`）
- `.forgejo/workflows/`：`ci.yml`（`main` 快速门禁与 `linux-musl` 交叉编译）、`container-smoke.yml`（Quadlet 校验、`linux/arm64` 只读冒烟、双架构构建校验与 `workflow_call` 复用入口）与 `container-publish.yml`（`v*` tag 冒烟门禁后推送双架构镜像至 Quay.io）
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

本地容器构建与只读验证（兼容 Docker；Linux / Podman 5 生产部署使用 `deploy/quadlet/iridoporth.container`）：

```sh
podman build -t iridoporth:local .
podman run --rm -p 127.0.0.1:8080:8080 \
  --read-only --cap-drop=ALL --security-opt=no-new-privileges \
  iridoporth:local
```

CI 与发布工作流（Codeberg Actions，运行于自建 `arm64-node22` 与 `arm64-podman` runner）：

- `ci.yml`：在 `push` `main` 与手动触发时于 `arm64-node22` 安装 `git-lfs`，运行 `zig build setup`、`zig build check` 及 `x86_64`/`aarch64-linux-musl` 静态交叉编译验证。
- `container-smoke.yml`：在 `main` 上容器/运维配方路径变更、`workflow_call` 与手动触发时于 `arm64-podman` 运行（仅 `contents: read`）；静态校验 `deploy/quadlet/iridoporth.container` 并使用 Buildah/Podman 完成 `linux/arm64` 临时回环端口只读容器冒烟（`/healthz`、`GET /` + CSP、`GET /api/nonexistent` `404`）；默认继续构建并校验 `linux/amd64,linux/arm64` 双架构 manifest（`workflow_call` 可传 `skip-multiarch-verify: true` 跳过）。
- `container-publish.yml`：仅在 `v*` tag 推送时运行；先调用 `container-smoke.yml`（跳过重复双架构校验）完成只读容器冒烟，通过后于 `arm64-podman` 以 Buildah 构建 `linux/amd64,linux/arm64` 多架构 OCI 清单并推送至 `quay.io/jh-skd/iridoporth`（正式 SemVer 推 `{{version}}`、`{{major}}.{{minor}}`、`latest`；预发布 tag 不覆盖浮动标签）。
- 维护约束：后续新增或修改任何容器 / 运维侧文件时，必须同步纳入 `.forgejo/workflows/container-smoke.yml` 的 `on.push.paths` 并由其只读容器冒烟测试覆盖。

## 文档索引

- [AGENTS.md](AGENTS.md)：仓库 AI 治理、文档结构与 Git 规范
- [ROADMAP.md](ROADMAP.md)：项目里程碑与验收标准真相源
- [CHANGELOG.md](CHANGELOG.md)：对外用法、配置、行为变更与限制记录
- [docs/irid.md](docs/irid.md)：`irid` 轻量 HTTP 基座架构原则、能力契约与边界
- [docs/irid_refactor_memo.md](docs/irid_refactor_memo.md)：`irid` 后续重构备忘（仅在用户明确要求时查阅，常规任务无需读取）
