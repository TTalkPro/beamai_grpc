# gRPC 基准（M11-05）

运行：`test/bench/run.sh [ours|grpcbox ...]`（环境变量 `DURATION`、`WARMUP`、`ROUNDS`）。ghz v0.120.0 在 docker 的
golang:1.24 里编译，缓存在 `~/.cache/beamai_grpc-refs/bench-bin`。

## 方法

- 两边跑同一个 `grpc.testing.TestService`：本仓是 interop 的 `bgi_server`（`--compression=none`，不主动压缩），
  grpcbox 是它自己仓库里的 interop 服务端（`interop/config/sys.config`，只改端口）。都是 h2c、本机回环。
- 两个服务端同时起着，每个场景里交替压（先本仓后 grpcbox），一共 3 轮，每项 2 s 预热 + 10 s，取 rps 中位数那一轮。
  .13 是共享机，这样做是为了让两边受到的负载干扰大致相同。
- ghz 用 `--duration-stop=wait`（到时等进行中的调用结束，不算成失败）。
- 本仓另外按进程类别统计 reductions：经 distributed Erlang 在压测开始和结束前 0.5 s 各取一次快照
  （`test/bench/bgb_probe.erl`）。“连接进程”是 cowboy 的连接进程（HTTP/2、拆帧、组帧），“handler”是每个 RPC
  的 handler 进程（解码、业务、编码）。

## 结果（2026-12-03）

i9-13900H 8 核，OTP 28，cowboy 2.21，grpcbox master 8a8de03（chatterbox）。负载从 15.0 涨到 15.4（1 分钟平均），
**绝对数字只看量级**，三轮之间差到 2～3 倍。

| 服务端 | 场景 | rps | p50 ms | p99 ms | 非 OK | 连接进程 % | handler % | 各轮 rps |
|---|---|---:|---:|---:|---:|---:|---:|---|
| ours | unary 空消息（c50，1 连接） | 4713 | 6.48 | 46.18 | 0 | 90.8 | 9.2 | 3616 / 8751 / 4713 |
| grpcbox | 同上 | 7091 | 6.29 | 15.13 | 0 | | | 4935 / 7091 / 7728 |
| ours | unary 空消息（c200，8 连接） | 12622 | 12.71 | 41.28 | 0 | 90.5 | 9.5 | 7672 / 28839 / 12622 |
| grpcbox | 同上 | 10075 | 14.10 | 69.99 | 0 | | | 7376 / 26853 / 10075 |
| ours | unary 1 KiB（c50，4 连接） | 14635 | 2.55 | 9.70 | 0 | 87.8 | 12.2 | 11048 / 16510 / 14635 |
| grpcbox | 同上 | 11192 | 3.36 | 18.03 | 0 | | | 5429 / 16935 / 11192 |
| ours | unary 256 KiB（c16，4 连接） | 2519 | 5.40 | 14.85 | 0 | 95.0 | 5.0 | 1907 / 3950 / 2519 |
| grpcbox | 同上 | 255 | 57.30 | 147.82 | 0 | | | 240 / 255 / 340 |
| ours | server streaming 100×1 KiB（c20，4 连接） | 1434 | 11.41 | 45.94 | 0 | 75.8 | 24.2 | 1234 / 1996 / 1434 |
| grpcbox | 同上 | 725 | 22.67 | 99.68 | 0 | | | 568 / 725 / 1155 |
| ours | bidi 10 来回×1 KiB（c20，4 连接） | 7262 | 2.32 | 6.70 | 0 | 75.8 | 24.2 | 4520 / 7262 / 9092 |
| grpcbox | 同上 | 3394 | 4.89 | 19.87 | 0 | | | 3394 / 2751 / 4011 |

（流式的 rps 是每秒完成的 RPC 数，每个 RPC 100 条或 10 来回消息。）

### 第二次运行（2026-12-03 晚，机器负载低）

同一套脚本，机器空一些（开始时 load average 0.88），绝对数字比上一轮高 2～7 倍，**两轮之间不可比**，
只看同一轮内的相对关系。另外加了一个 `grpcbox_bigwin` 对照：grpcbox 的 `server_opts.initial_window_size`
从 65535 调到 1 MiB（`GRPCBOX_WINDOW` 可改）。

| 服务端 | 场景 | rps | p50 ms | p99 ms | 非 OK | 连接进程 % | handler % | 各轮 rps |
|---|---|---:|---:|---:|---:|---:|---:|---|
| ours | unary 空消息（c50，1 连接） | 10616 | 4.32 | 12.35 | 0 | 90.0 | 10.0 | 10616 / 10250 / 11029 |
| grpcbox | 同上 | 12151 | 4.04 | 5.08 | 0 | | | 12151 / 11991 / 12301 |
| ours | unary 空消息，8 连接 | 43893 | 2.82 | 10.17 | 0 | 89.5 | 10.5 | 43893 / 44084 / 41878 |
| grpcbox | 同上 | 39713 | 3.58 | 14.05 | 0 | | | 40585 / 39713 / 39043 |
| ours | unary 1 KiB | 31259 | 1.20 | 3.75 | 0 | 86.7 | 13.3 | 32039 / 31259 / 28294 |
| grpcbox | 同上 | 23569 | 1.64 | 7.74 | 0 | | | 23569 / 24309 / 17004 |
| ours | unary 256 KiB | 6675 | 2.05 | 4.98 | 0 | 95.0 | 5.0 | 6675 / 6208 / 6751 |
| grpcbox | 同上 | 575 | 27.17 | 44.87 | 0 | | | 557 / 575 / 591 |
| grpcbox_bigwin | 同上（窗口 1 MiB） | 537 | 28.66 | 50.41 | 0 | | | 590 / 537 / 485 |
| ours | server streaming 100×1 KiB | 2469 | 7.82 | 12.94 | 0 | 75.9 | 24.0 | 2828 / 2469 / 2157 |
| grpcbox | 同上 | 1326 | 14.13 | 33.66 | 0 | | | 1339 / 1326 / 1213 |
| ours | bidi 10 来回×1 KiB | 11560 | 1.50 | 3.44 | 0 | 75.2 | 24.8 | 11783 / 11560 / 10567 |
| grpcbox | 同上 | 6540 | 2.79 | 6.62 | 0 | | | 6717 / 5763 / 6540 |

### 第三次运行（2026-12-04，连接进程优化之后，机器负载高）

做完连接进程里本仓可改的部分（content-type 快速路径、`grpc-accept-encoding` 缓存、固定响应头每流算一次）后重测。
开始时 load average 1.72，结束时 14.35（同机有别的编译），各轮波动大，**只看同一轮内的相对关系**。

| 服务端 | 场景 | rps | p50 ms | p99 ms | 非 OK | 连接进程 % | handler % | 各轮 rps |
|---|---|---:|---:|---:|---:|---:|---:|---|
| ours | unary 空消息（c50，1 连接） | 9015 | 4.85 | 18.31 | 0 | 90.4 | 9.5 | 9015 / 8052 / 10473 |
| grpcbox | 同上 | 9953 | 4.64 | 9.91 | 0 | | | 9953 / 7134 / 10145 |
| ours | unary 空消息，8 连接 | 28991 | 5.68 | 15.69 | 0 | 89.9 | 10.1 | 33383 / 28991 / 24303 |
| grpcbox | 同上 | 32370 | 4.10 | 20.66 | 0 | | | 29713 / 34512 / 32370 |
| ours | unary 1 KiB | 23071 | 1.67 | 5.62 | 0 | 87.8 | 12.2 | 30789 / 20628 / 23071 |
| grpcbox | 同上 | 22351 | 1.80 | 7.03 | 0 | | | 22372 / 22351 / 17040 |
| ours | unary 256 KiB | 5972 | 2.29 | 5.43 | 0 | 95.2 | 4.8 | 5972 / 6121 / 5586 |
| grpcbox | 同上 | 467 | 33.09 | 61.12 | 0 | | | 505 / 467 / 458 |
| grpcbox_bigwin | 同上（窗口 1 MiB） | 491 | 30.96 | 64.32 | 0 | | | 424 / 533 / 491 |
| ours | server streaming 100×1 KiB | 1762 | 9.69 | 26.39 | 0 | 78.1 | 21.9 | 1620 / 2509 / 1762 |
| grpcbox | 同上 | 1244 | 14.85 | 38.66 | 0 | | | 1244 / 1286 / 1037 |
| ours | bidi 10 来回×1 KiB | 6585 | 2.58 | 7.58 | 0 | 78.6 | 21.4 | 9309 / 5840 / 6585 |
| grpcbox | 同上 | 3842 | 4.09 | 20.92 | 0 | | | 5051 / 3842 / 3057 |

单连接空消息 unary 落后约 9%（第二次运行是 13%），8 连接时互有胜负；这点改进在本轮的噪声范围内，分不出来。
连接进程仍占九成 reductions，剩下的开销在 cowboy / cowlib 里（见下面 eprof）。

## 观察

1. **单连接小消息 unary 落后 grpcbox**（第一次运行约 1/3，负载低的第二、三次运行 9%～13%），多连接时持平。瓶颈是连接进程：一个连接的全部 RPC 的 HTTP/2
   处理都在这一个进程里，占九成 reductions；handler 进程只占一成。
2. **大消息与流式领先 2～10 倍**。原先猜 256 KiB 的差距来自 grpcbox 的 `initial_window_size`（65535，
   每 64 KiB 一次 WINDOW_UPDATE）；**实测不对**：把它的窗口调到 1 MiB（`grpcbox_bigwin`）后 rps 没有变化
   （575 → 537，还在噪声范围内）。差距来自 chatterbox 侧的数据处理，不是流控窗口。
3. **全程 0 个非 OK**。M11 之前 cowboy 的缺省防洪上限（每 10 s 10000 帧等）会在每秒几千次 unary 时回
   GOAWAY ENHANCE_YOUR_CALM，ghz 看到大量 `unavailable`；放宽缺省值后消失（grpc-server.md §12）。

### 连接进程的开销（eprof，单连接空消息 unary，3 s，约 12000 次 RPC）

| 函数 | 时间占比 | 来源 |
|---|---:|---|
| `erts_internal:port_command/3` | 21.3% | socket 写：每个 RPC 4 次（响应头、DATA、trailers、窗口 / PING 等），未合并 |
| `binary:match/2` | 12.7% | cowlib 校验每个响应头的名字和值（`cow_http`），每个 RPC 约 16 次 |
| `lists:nth_1/2` | 3.4% | cow_hpack 的动态表是列表，按下标查 |
| `maps:fold_1/4`、`maps:try_next/2` | 4.7% | cow_http2_machine 每次发送遍历全部流算连接缓冲大小 |
| `cow_hpack:enc_huffman/2` | 2.3% | 响应头的 Huffman 编码 |
| `string:lowercase_bin/3` | 1.5% | 本仓：`bg_headers` 解析 content-type、`bg_codec:lookup` 按子类型找编解码器 |
| `bg_metadata:key_chars/1` | 1.2% | 本仓：逐字节校验 metadata 键 |
| `erlang:spawn_link/3` + `bgs_stream:start/6` | 1.4% | 每个 RPC 起一个 handler 进程 |

256 KiB unary 时多出来的是 `erlang:iolist_to_binary/1`（5.1%）与 `cow_iolists:split/3`（2.6%）：cowboy 把消息切成
16 KiB 的 DATA 帧。

大头在 cowboy / cowlib 里，本仓能直接改的约 3%。可做的（M12，按收益排）：

- 响应头少给 cowlib 校验：content-type、`grpc-accept-encoding` 等固定值预先编码；metadata 校验与 cowlib 的
  重复，只留一处；
- `bg_codec:lookup/1`、`parse_content_type` 对常见值（`application/grpc`、`application/grpc+proto`）走快速路径；
- unary 的响应头、消息、trailers 已经一次交给连接进程，但 cowboy 仍分几次写 socket，合并要改 cowboy；
- hpack 动态表、连接缓冲大小的遍历是 cowlib 的实现，只能提给上游。
