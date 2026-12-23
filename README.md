# iridoporth

## 简介

`iridoporth` 是一个轻量的个人站点应用：后端基于零依赖 Zig `0.17.1` HTTP 基座 `irid`，前端基于 Vite、React 与 TypeScript 构建四时段舷窗落地页，最终打包为极简只读非 root `scratch` 容器镜像。

## 功能特性

- **舷窗落地页与可扩展框架**：提供晨曦、白昼、黄昏、夜空四时段 WebP 舷窗 Home 页（含渐进占位、桌面光学视差与 `prefers-reduced-motion` 支持）、单 DOM 响应式顶栏框架与极简 404 页。
- **双语与双主题**：内置中英双语（`en` / `zh-CN`）与明暗主题切换，支持无闪烁初始化与跨标签同步。
- **极简只读容器与最小生产加固**：提供有界并发、读写超时、静态 MIME 白名单、分级缓存、ETag / `304`、CSP 安全响应头、`GET`/`HEAD /healthz` 健康检查与 `SIGINT`/`SIGTERM` 优雅停机。

## 快速开始

### 使用 GHCR 预构建镜像（`linux/amd64` / `linux/arm64`）

```sh
podman run --rm -p 127.0.0.1:8080:8080 \
  --read-only --cap-drop=ALL --security-opt=no-new-privileges \
  ghcr.io/jh-skd/iridoporth:0.1.0
```

上述命令同样兼容 `docker run`。启动后访问 `http://127.0.0.1:8080`，健康检查端点为 `GET /healthz`。

可通过环境变量覆盖默认配置（详见 [`.env.example`](.env.example)）：

| 变量 | 说明 | 容器默认值 |
| :--- | :--- | :--- |
| `IRIDOPORTH_ADDR` | 监听地址与端口 | `0.0.0.0:8080` |
| `IRIDOPORTH_STATIC_DIR` | 静态资源目录；设为空字符串关闭静态托管，非空但目录缺失时启动即失败 | `/srv/www` |
| `IRIDOPORTH_MAX_CONNS` | 有界并发连接上限（`1..=4096`） | `64` |
| `IRIDOPORTH_LOG_LEVEL` | 日志级别（`debug` / `info` / `warn` / `err`） | `info` |

### 使用 Podman Quadlet 常驻运行（systemd）

将仓内 [`deploy/quadlet/iridoporth.container`](deploy/quadlet/iridoporth.container) 安装到 rootless `systemd --user`（默认追踪 `0.1` 补丁标签，含只读与最小权限加固）：

```sh
mkdir -p "$HOME/.config/containers/systemd"
cp deploy/quadlet/iridoporth.container "$HOME/.config/containers/systemd/"
loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user start iridoporth.service
```

如需自动跟进 `0.1.x` 镜像更新，可额外启用：

```sh
systemctl --user enable --now podman-auto-update.timer
```

源码开发、构建校验与贡献指引请见 [`CONTRIBUTING.md`](CONTRIBUTING.md)。

## 许可证

本项目采用 [MIT License](LICENSE) 开源许可。
