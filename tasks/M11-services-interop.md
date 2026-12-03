# M11 内置服务、互通、基准

设计：[grpc-server.md](../designs/grpc-server.md) §9，[00-overview.md](../designs/00-overview.md) §6

- ☐ **M11-01** health v1：Check / List / Watch、`set_status`、停机时置为 NOT_SERVING。
- ☐ **M11-02** reflection v1 + v1alpha：四类请求 + list_services，数据来自 `bpb_descriptor`；用 grpcurl（docker）验证 `list`、`describe`。
- ☐ **M11-03** interop：编译 `grpc-proto/grpc/testing/*.proto`，实现 TestService 的 server 与 client（`test/interop/`）。
- ☐ **M11-04** grpc-go interop client → 本仓 server，本仓 client → grpc-go interop server（docker 脚本 `test/interop/run.sh`），用例：empty_unary、large_unary、client_streaming、server_streaming、ping_pong、empty_stream、timeout_on_sleeping_server、cancel_after_begin、cancel_after_first_response、status_code_and_message、special_status_message、custom_metadata、unimplemented_method、unimplemented_service、client_compressed_unary/streaming、server_compressed_unary/streaming。
- ☐ **M11-05** 基准：ghz（docker）压 unary 和流式；与 grpcbox 做同条件比较；连接进程拆帧的开销；结果写进 `designs/bench-grpc.md`。
- ☐ **M11-06** 发送背压的精确方案评估（gun event_handler）；服务端 ping strike / MAX_CONNECTION_AGE 方案评估（grpc-server.md §7 第 2 点）。
- ☐ **M11-07** 文档：各 app 的 README、`examples/` 里的 route_guide 示例、从 grpcbox 迁移的说明。

验收：互通用例全部通过；基准数据已记录。
