# route_guide 示例

gRPC 官方 route_guide 的 Erlang 版：一个服务演示四种调用方式。proto 取自 grpcbox 的测试数据
（删掉了两个测试用的 RPC）。

- `src/rg_server.erl`：服务端，实现生成的 `routeguide_route_guide_bhvr`
  （unary `get_feature`、server streaming `list_features`、client streaming `record_route`、bidi `route_chat`）；
- `src/route_guide.erl`：客户端，用生成的 `routeguide_route_guide_client` 依次调用四个方法。

```sh
rebar3 compile          # 先由插件生成 src/pb/ 下的代码
rebar3 shell
1> route_guide:demo().
```

服务端打开了 `health` 与 `reflection`，起着的时候可以用 grpcurl 看：

```sh
grpcurl -plaintext localhost:<port> list
grpcurl -plaintext -d '{"latitude": 409146138, "longitude": -746188906}' \
  localhost:<port> routeguide.RouteGuide/GetFeature
```

仓库内用 `_checkouts` 指向 `../../apps`；仓库外的项目把依赖写成 git 或 hex 依赖，见
[designs/rebar3-plugin.md](../../designs/rebar3-plugin.md) §1。从 grpcbox 迁移见
[docs/grpcbox-migration.md](../../docs/grpcbox-migration.md)。
