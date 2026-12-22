# irid 重构备忘录

## 已知问题上报

```text
500 错误响应会丢掉 securityHeaders
按推荐顺序 logger -> recovery -> securityHeaders 挂载时，业务报错触发 recovery 的 res.resetDraft() 会把 securityHeaders 提前写进 draft 的安全头一并清掉（middleware.zig）；而把 securityHeaders 挪到 recovery 外层也没用，因为它是在 next.call 前写头的，照样会被里层的 resetDraft() 清空。意味着所有 500 响应都不带 nosniff / CSP（安全扫描有时会挑这个刺）。
  
Io.Threaded 并发槽与 ServerConfig.max_connections 的隐式耦合
main.zig 需要自己保证 Io.Threaded.concurrent_limit >= ServerConfig.max_connections，并且不能把其他常驻阻塞任务丢进同一个 io 抢占连接槽（所以 signal.zig 刻意用 std.Thread.spawn 绕开 io）。目前只能靠读 Server.zig 源码和文档记住这条约束。

回调配置未走类型安全绑定：irid.bind / bindMiddleware 做得很优雅，但 LoggerConfig.log_fn 与 RecoveryConfig.on_error 仍直接暴露原始 ctx: ?*anyopaque，无状态回调也要多写一个占位参数（logging.zig）。
单测 stderr 触发误导性输出：pkg/irid 有两个测试走默认 std.log.scoped(.irid).warn 往 stderr 打印日志，Zig 0.17.1 测试运行器看到非空 stderr 会顺带打印 failed command: ...（即使退出码是 0），在集成进 zig build check 时容易让调用方误以为单测失败。

常量 JSON 响应：res.json 面向结构体序列化且必须传 allocator，像 /healthz 返回字面量 JSON 时要切到 res.bytes("application/json; charset=utf-8", ...)（health.zig），问题不大，但第一次写得翻一下 http_io.zig。

204/304 可能被意外写入content-type
位置:Z http_io.zig、 Z http_io.zig
text() / bytes() / json() 在调用 sendBytes 检 omitsContentLengthAndBody(self. status_code)
之前就设置了content-type 头。虽然响应体被省略，但无body的204/304 仍可能携带content-type。

路由匹配遇 405 不回退参数节点
位置:zRouter.zig
同时注册 POST /users/{id}与GET /users/me 时，请求 POST /users/me 会先命中静态节点"me" 并得到method_not_allowed (!= .not_found)，因此直接返回 405,不会继续匹配 POST /users/{id}。属于
常见的Trie权衡，若后续业务需要参数兜底需留意。

Server.init未校验超时配置为 0的情况
位置:zServer.zig
仅校验了 max_connections、
max_header_bytes io_buffer_bytes  saturation_warn_interval
ms;若误将read_header_timeout_ms、write_timeout_ms等设为0，会导致连接立即超时或停机跳过宽
限期。

DeadlineWriter 每次写 chunk都开关 0_NONBLoCK 的开销
位置:Z io_deadline.zig
每次 drain()都会执行fcntl(GETFL)+fcntl(SETFL)+sendmsg
+fcntl(SETFL)三次额外系统调用。
注释中已说明是为了绕过macOS XNU上MSG_DONTWAIT 无效的问题，但Linux 下可以按平台条件跳过这几次
fcntl以减少开销。
```

## 调查思索

1. signal.zig 优雅退出相关功能能否做成 irid 能力？
2. 代码异味：
```zig
fn shutdownServer(raw: *anyopaque) void {
    const srv: *irid.Server = @ptrCast(@alignCast(raw));
    srv.shutdown();
}
```
3. logger 依照 reponse 的 status_code 写日志，耦合了 logger 和 recovery，还间接强制绑定了 middleware 顺序
4. Server 中这一段疑似代码异味，主张将 irid 的 core：server, handler(middleware) 内容收敛到足够逐行用自然语言描述清楚意图，将所有的好心/隐式行为切割出去，打包成互相独立且不耦合 core 的 extension。
```zig
        if (!res.headers_sent) {
            res.resetDraft();
            res.keep_alive = false;
            _ = res.status(.internal_server_error);
            res.text("Internal Server Error\n") catch {};
        }
```