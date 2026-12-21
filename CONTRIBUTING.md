# Contributing

## 项目概览

### 技术栈与架构边界

- 后端基座：Zig `0.17.1` 零依赖模块 `pkg/irid/`（仅基于 `std`，核心与驱动解耦，上游兼容绕路集中隔离于 `pkg/irid/compat/`）

### 工具链要求

- Zig `0.17.1`
- Bun
- `lefthook`

### 顶层目录职责

- `build.zig`：注册 `irid` 模块与单元测试入口
- `pkg/irid/`：零依赖 HTTP/1.1 基座（`header`/`path`/`http_io`/`handler`/`Router`/`Server` 核心、`defaults` 404/405 兜底、`mime`/`middleware`/`static`/`testing` 拓展、`compat/` 上游临时绕路）
- `docs/`：常驻架构与专题文档

## 开发验证

首次克隆后安装本地 Git 钩子：

```sh
lefthook install
```

验证门禁：

```sh
zig fmt --check build.zig pkg/irid
zig build test
zig build test -Doptimize=ReleaseFast
lefthook validate
lefthook run pre-commit
```

## 文档索引

- [AGENTS.md](AGENTS.md)：仓库 AI 治理、文档结构与 Git 规范
- [ROADMAP.md](ROADMAP.md)：项目里程碑与验收标准真相源
- [CHANGELOG.md](CHANGELOG.md)：对外用法、配置、行为变更与限制记录
- [docs/irid.md](docs/irid.md)：`irid` 轻量 HTTP 基座架构原则、能力契约与边界
