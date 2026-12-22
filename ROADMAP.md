# ROADMAP

## Now

### v0.1.0 — 网站基座、导航框架与 Home 落地页

- 完成 Zig（0.17.1）HTTP 服务与 Vite + React + TypeScript 前端工程脚手架及本地验证门禁（已实施：`pkg/irid/` `0076911`..`7bc01b0`、`server/` + `zig build check` + `scripts/dev.sh` `6420efe`..`bcaf7cb`、`web/` + `bun run check` `ef334fa`）
- 确定前端视觉风格，实现可扩展顶栏框架（显式放弃 Blog / Gallery 占位页）与 Home 舷窗落地页（已实施 `ef334fa`）
- 提供端口暴露的容器化打包方案（待收尾：后端静态 `scratch` `Dockerfile` 已实施 `bcaf7cb`，待接入前端多阶段构建与 `scripts/dev.sh` 双进程）

**验收标准**：
- 本地与容器内均可一键启动并访问 Home 页（`scripts/dev.sh` 在 `web/dist` 就绪时可自动托管；双进程与容器多阶段构建待收尾）
- 后端满足最小生产加固契约（有界并发、连接超时、路径规范化与 MIME 白名单、分级缓存、HTML/响应头安全过滤、健康检查）
- 文档与验证门禁全部通过

## Next

### v0.2.0 — Blog 博客发布页与内容管线

- 实现仓内独立博客编译 CLI，将外部纯 GFM 博客仓库预编译为可供服务端直接托管的静态内容包
- 实现 Blog 列表页（单篇与系列组织）与文章详情页（完整还原外部博客的 GFM 排版、代码、公式与配图，支持社交分享预览与 RSS）
- 支持通过挂载卷原子切换内容包，发文章无需重建网站容器

### `irid` 基座重构调整

- 重构并完善 `pkg/irid/` 既有设计与实现瑕疵

## Later

- Gallery 个人摄影作品发布页：沿用单篇/系列组织方式，引入 S3 兼容对象存储（如 Cloudflare R2），为每张照片提供稳定的公开访问与社交媒体分享直链（含 Open Graph 预览）
