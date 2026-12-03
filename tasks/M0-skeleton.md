# M0 伞库骨架

设计：[00-overview.md](../designs/00-overview.md) §3、§5

- ☐ **M0-01** 根 `rebar.config`：`minimum_otp_vsn "28"`、`project_app_dirs ["apps/*"]`、erl_opts 同 beamai_extra、`check` alias（xref、dialyzer、eunit、ct）、test profile 加 proper / meck / gpb（只作对拍）。
- ☐ **M0-02** 六个空 app：beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc、beamai_grpc_server、beamai_grpc_client，各自带 `.app.src`、`README.md`，依赖按总览 §3 的方向配置。
- ☐ **M0-03** 依赖锁定：cowboy 2.20.0、gun 2.7.0、telemetry 1.x，生成 `rebar.lock`。
- ☐ **M0-04** `scripts/fetch-refs.sh`：把参考资料拉到 `~/.cache/beamai_grpc-refs`（固定 commit，与总览 §2 一致）；补拉 googleapis 的 `google/rpc/{status,code,error_details}.proto`；下载 protoc 官方 release 二进制到 `~/.cache/beamai_grpc-refs/bin`，只给测试用。
- ☐ **M0-05** `README.md`、`CHANGELOG.md`、`.gitignore`（加 `_build`、生成物），在 README 里写明许可证说明：整仓 Apache-2.0，参照 gpb 重写，不含 gpb 代码。

验收：`rebar3 compile`、`rebar3 check` 在 .13 通过（空 app）。
