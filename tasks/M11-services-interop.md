# M11 内置服务、互通、基准

设计：[grpc-server.md](../designs/grpc-server.md) §9，[00-overview.md](../designs/00-overview.md) §6

- ☑ **M11-01** health v1：Check / List / Watch、`set_status`、停机时置为 NOT_SERVING。
- ☑ **M11-02** reflection v1 + v1alpha：四类请求 + list_services，数据来自 `bpb_descriptor`；用 grpcurl（docker）验证 `list`、`describe`。
- ☑ **M11-03** interop：编译 `grpc-proto/grpc/testing/*.proto`，实现 TestService 的 server 与 client（`test/interop/`）。
- ☑ **M11-04** grpc-go interop client → 本仓 server，本仓 client → grpc-go interop server（docker 脚本 `test/interop/run.sh`），用例：empty_unary、large_unary、client_streaming、server_streaming、ping_pong、empty_stream、timeout_on_sleeping_server、cancel_after_begin、cancel_after_first_response、status_code_and_message、special_status_message、custom_metadata、unimplemented_method、unimplemented_service、client_compressed_unary/streaming、server_compressed_unary/streaming。
- ☑ **M11-05** 基准：ghz（docker）压 unary 和流式；与 grpcbox 做同条件比较；连接进程拆帧的开销；结果写进 `designs/bench-grpc.md`。
- ☑ **M11-06** 发送背压的精确方案评估（gun event_handler）；服务端 ping strike / MAX_CONNECTION_AGE 方案评估（grpc-server.md §7 第 2 点）。
- ☑ **M11-07** 文档：各 app 的 README、`examples/` 里的 route_guide 示例、从 grpcbox 迁移的说明。

验收：互通用例全部通过；基准数据已记录。

## 结果（2026-12-03）

- M11-01/02：`beamai_grpc_health`、`bgs_reflection`，服务端选项 `health` / `reflection`；`bgs_builtin_SUITE` 13 例；
  `scripts/check-grpcurl.sh`（grpcurl v1.9.3）list / describe / JSON 调用 / health Check 通过。
- M11-03/04：`test/interop/run.sh self | go-client | go-server` 全部通过：48 项 PASS，6 项有理由跳过
  （grpc-go v1.72.0 的 interop client 没有 client_compressed_unary/streaming；它的 server 不检查 `expect_compressed`，
  本仓 client 的 client_compressed_* 对它跳过）。期间修了 `bg_codec` 对 import 类型报 `unknown_message`、
  服务端防洪缺省值。
- M11-05：`test/bench/run.sh`，结果与分析见 [designs/bench-grpc.md](../designs/bench-grpc.md)：单连接小消息 unary
  落后 grpcbox 约 1/3（连接进程占九成 reductions，大头在 cowlib），多连接持平，大消息与流式领先 2～10 倍，全程 0 个非 OK。
- M11-06：评估见 designs/grpc-client.md §11（精确发送背压：gun event_handler 做不到，等 gun 暴露本地缓冲）与
  designs/grpc-server.md §12（MAX_CONNECTION_AGE 可用 `sys:terminate` 走 cowboy 的优雅 GOAWAY，已实测，排进 M12；
  ping strike / 主动 PING 要 cowboy 支持）。
- M11-07：各 app README；`examples/route_guide`（四种调用，进 `scripts/check-examples.sh`）；
  [docs/grpcbox-migration.md](../docs/grpcbox-migration.md)。
