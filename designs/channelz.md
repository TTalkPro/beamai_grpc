# channelz（gRFC A14）

`grpc.channelz.v1.Channelz` 服务：查看本节点上的服务端、监听、server 连接、channel、subchannel、client
连接的状态与计数，供排查（grpcdebug 等工具可以直接连）。

## 1. 用法

```erlang
beamai_grpc_server:start(admin, #{port => 9000, services => #{}, channelz => true}).
```

- `channelz => true` 只决定是否在这个服务端上**提供**服务；数据总是收集，服务看到的是整个节点的实体，
  不限于提供它的服务端。可以只在一个管理用的服务端上打开。
- 七个 RPC 都实现：`GetTopChannels`、`GetServers`、`GetServer`、`GetServerSockets`、`GetChannel`、
  `GetSubchannel`、`GetSocket`。分页按 id 升序，`start_*_id` 起（含），`max_results` ≤ 0 时取 100，
  `end` 表示没有更多；找不到（或 id 的种类不对）回 `NOT_FOUND`；`GetSocket` 的 `summary` 为真时只给 ref 与 data。

## 2. 实体与数据

| 实体 | 何时登记 / 注销 | 数据 |
|---|---|---|
| Server | 监听起来时 / 监听停掉（拥有者是 ranch 的监听监督进程） | calls started / succeeded / failed、最近一次开始时间；trace（创建时间） |
| listen socket | 同上，父实体是 Server | local 地址（`ranch:get_addr/1`） |
| server socket | 连接上第一个流到来时 / 连接进程退出 | streams started / succeeded / failed、messages sent / received、最近对端开流 / 发 / 收消息时间；local / remote 地址；TLS 时带对端证书 |
| Channel | channel 进程起来时 / 退出 | 对外状态、target、calls 计数与最近开始时间；trace：创建、每次对外状态变化 |
| Subchannel | subchannel 进程起来时 / 退出，父实体是 Channel | 状态、地址、calls 计数（**按尝试**计，重试 / hedge 各算一次）；trace：创建、状态变化 |
| socket（client） | gun 连接连上时 / gun 进程退出，父实体是 Subchannel | 同 server socket（最近开流是本端），另有 `remote_name`；TLS 时带密码套件名与对端证书 |

- 计数口径：服务端在 init 里就拒绝的请求（405 / 415 / 方法不存在等）不计。calls（server、channel、subchannel）
  按 gRPC 状态：以 OK 结束的算 succeeded，其余（含取消、deadline）算 failed。socket 上的 streams 按 A14：
  服务端发出了 END_STREAM（trailers，不管状态）、客户端收到了 END_STREAM 算 succeeded，RST / 断开算 failed。
  channel 的 calls 是应用看到的调用，subchannel 与 socket 按尝试。
- channel 的 target 是用户写的 target（`dns:///h:443`、`h:p`、多个地址用 `,` 连接）。
- 列表与分页按 id 升序。
- 没有流的 server 连接看不到（第一个流到来时才登记）。
- client socket 的计数放在 subchannel 的计数器里，换连接时清零；GOAWAY 之后还在排空的旧连接仍会登记，
  但它的计数并进了新连接。
- 不实现：`SocketOption`、flow control window、keep_alives_sent、`received_goaway_error`、
  `peer_max_concurrent_streams`、channel 的子 channel；trace 只记上面列的事件。

## 3. 实现

- `bg_channelz`（`beamai_grpc`）：登记进程（`beamai_grpc` 应用的监督树里，新增了 `beamai_grpc_app` /
  `beamai_grpc_sup`）+ protected ETS。登记 `register(Kind, Parent, Name, DataFun, Owner)` 是一次同步调用，
  只在实体创建时发生；登记进程监视拥有者，退出即删除。登记表只存 id、种类、父 id、名字和**数据函数**，
  查询时在查询方进程里调用数据函数取当前值（计数器、`persistent_term` 里的 channel 状态、subchannel 的状态）。
  trace 每个实体最多留 32 条。没有起 `beamai_grpc` 应用时登记返回 0，其余操作什么都不做。
- 计数都用 `counters`，在调用路径上直接加，不经过任何进程：
  - 服务端：`cz_calls`（server 级，放在协议选项里）与连接级计数器（连接进程的进程字典），在 `bgs_stream` 里加；
  - 客户端：channel 的 `calls` 在 `bgc_call` 的开始 / 结束时加；subchannel 原来的进行中计数器扩成 13 格，
    尝试开始 / 结束、发 / 收消息时在 `bgc_call` 里加（下标见 `bgc_subchannel` 的 moduledoc）。
- 服务 `bgs_channelz`（`beamai_grpc_server`），proto 随 `beamai_protobuf` 的内置 proto 分发，
  `scripts/bootstrap.sh` 生成 `grpc_channelz_v1_channelz_pb`。
- 测试：`bg_channelz_tests`（登记、分页、trace 上限、拥有者退出、转换）、`bgc_SUITE` 的 `channelz` 组
  （真实调用之后经服务逐层查 channel → subchannel → socket、server → 监听 / 连接，核对计数；分页；停掉后注销；
  错误）。
