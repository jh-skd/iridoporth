# Contributing

## 项目概览

### 技术栈与架构边界

### 工具链要求

- Zig `0.17.1`
- Bun
- `lefthook`

### 顶层目录职责

## 开发验证

首次克隆后安装本地 Git 钩子：

```sh
lefthook install
```

验证门禁：

```sh
lefthook validate
lefthook run pre-commit
```

## 文档索引

- [AGENTS.md](AGENTS.md)：仓库 AI 治理、文档结构与 Git 规范
- [ROADMAP.md](ROADMAP.md)：项目里程碑与验收标准真相源
- [docs/irid.md](docs/irid.md)：`irid` 轻量 HTTP 基座架构原则、能力契约与边界
