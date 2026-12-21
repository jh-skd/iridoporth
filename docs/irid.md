# `irid` 架构与能力边界

面向 Zig `0.17+` 的零依赖轻量 HTTP 基座：以 `Server`、`Handler`、`Middleware`、`Router` 为核心，在其上提供按需装配的协议兜底、中间件与静态托管工具。

## 架构原则

- **零依赖、无业务耦合**：仅基于 Zig `std`，无 C 依赖，不预设上层业务结构或路由前缀
- **显式依赖与窄绑定**：`Router`、`Handler`、`Middleware` 均为非泛型类型；业务依赖与 `std.Io` 通过 `{ ctx, fn }` 显式窄绑定，连接级复用的 `ArenaAllocator` 仅向签名显式声明的处理器透传
- **空链与按需装配**：`Router` 初始零中间件；所有中间件与便捷处理器均为显式工具函数，由调用方自主拼装；`404` / `405` 经初始化配置显式暴露默认实现并支持覆盖
- **尊重 `std.http` 零拷贝语义**：遵循 `std.http` 读取请求体后请求头切片失效契约，辅以文档注释与安全模式断言约束
- **核心与驱动解耦**：核心路由、管线与静态托管不绑定 socket 循环，支持无网络进程内测试；驱动层面向 `std.Io` 接口（Zig `0.17.1` 下超时驱动运行于 POSIX `Io.Threaded`，上游绕路集中隔离于 `compat/`）
- **资源边界显式可控**：并发连接、请求头、请求体、keep-alive 排空、内存索引与读写超时均设显式上限
- **部署前提**：运行在反向代理或边缘隧道之后，由外层承担 TLS、HTTP/2、边缘压缩与公网限流

## 能力分层

### 核心基座
- **路由与派发**（`Router`）：段级 Trie（静态 > 参数 `{name}` > 尾通配 `*`）与分组；公开纯查询 `CompiledRouter.match`；提供顶层 `useFallback` 责任链（仅在 `.not_found` 时按 `global -> fallback -> not_found` 执行）；自动处理 `HEAD` 与 `405`（预填 RFC 9110 `Allow` 头），`404`/`405` 统一经过全局中间件；未捕获错误向调用方边界传播
- **扁平中间件管线**（`Handler` / `Middleware` / `Next`）：启动期 `compile()` 展平每路由中间件链，请求期零分配栈式推进；绑定对象生命周期由调用方显式持有
- **HTTP/1.x 封装**（`Request` / `Response`）：全构建模式（含 Release）响应头 RFC 9110 校验、`appendHeader` 多值头与 `HeadersAlreadySent` 写后保护、大小写无关 `Expect: 100-continue`、合规 `204`/`304`/`HEAD` 语义与有界 keep-alive 排空
- **可控运行时**（`Server`）：`Server.init` 校验关键配置；`Io.Semaphore`（`accept` 前背压）+ `Io.Group.concurrent` 有界并发；拆分 `read_header_timeout_ms` / `read_body_timeout_ms` 并对响应采用首写懒触发 `write_timeout_ms`；零额外并发槽的 `active_connections` + `drained_event` 宽限期优雅停机，并统一在连接边界收口取消/断连/未捕获错误

### 协议兜底与便捷拓展
- **默认协议处理器**（`defaults`）：极简 `404` 与 `405` 处理器，经 `RouterOptions` 显式默认且可完全替换
- **工具中间件**（`middleware`）：按需装配的 `recovery`（消费业务错回 `500`，重抛 `Canceled`/传输错）、`logger`（栈快照路径防悬空，记录 `LogEntry.err` 并重抛）与可配 `securityHeaders`；推荐顺序 `logger -> recovery -> securityHeaders`
- **静态资源与 SPA 托管**（`static` / `mime`）：根目录支持软链切换（`root_path` 跟软链），内部子目录与文件严格禁用 `follow_symlinks = false` 并开启 `resolve_beneath = true`；调用方显式填表的空默认 `MimeTable` 白名单、强 `ETag`/`304`、按前缀可配 `Cache-Control`、双阈值内存/流式分层；提供 `tryServePath`、`serveWildcard`（前缀挂载）、`serveMiddleware` 与基于 `Accept: text/html` HTTP 语义的 `spaFallbackMiddleware`，以及支持无 UAF 原子切换的 `AssetStore`
- **进程内测试工具**（`testing`）：基于 `std.Io.Reader`/`Writer` 的无网络请求测试驱动（透出 `headers_sent` 与 `err`）

## 显式不做

- 跨第三方 HTTP 框架/事件循环的传输抽象
- 边缘层能力（TLS、HTTP/2、运行时压缩、公网 WAF/限流）
- 重型框架能力（自动化 DI 容器、ORM、模板引擎、HTML 消毒、Session/认证、Multipart/Cookie、WebSocket/SSE）
- 进程全局信号接管（`SIGTERM`/`SIGINT` 由应用入口桥接至 `Server.shutdown()`）
