# M0 伞库骨架

设计：[00-overview.md](../designs/00-overview.md) §3、§5

- ☑ **M0-01** 根 `rebar.config`：`minimum_otp_vsn "28"`、`project_app_dirs ["apps/*"]`、erl_opts 同 beamai_extra、`check` alias（xref、dialyzer、eunit、ct）、test profile 加 proper / meck / gpb（只作对拍）。
- ☑ **M0-02** 六个空 app：beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc、beamai_grpc_server、beamai_grpc_client，各自带 `.app.src`、`README.md`，依赖按总览 §3 的方向配置。
- ☑ **M0-03** 依赖锁定：cowboy 2.21.0、gun 2.8.0、telemetry 1.4.3，生成 `rebar.lock`。
- ☑ **M0-04** `scripts/fetch-refs.sh`：把参考资料拉到 `~/.cache/beamai_grpc-refs`（固定 commit，与总览 §2 一致）；补拉 googleapis 的 `google/rpc/{status,code,error_details}.proto`；下载 protoc 官方 release 二进制到 `~/.cache/beamai_grpc-refs/bin`，只给测试用。
- ☑ **M0-05** `README.md`、`CHANGELOG.md`、`.gitignore`（加 `_build`、生成物），在 README 里写明许可证说明：整仓 Apache-2.0，参照 gpb 重写，不含 gpb 代码。

验收：`rebar3 compile`、`rebar3 check` 在 .13 通过（空 app）。

## 结果（2026-12-02）

- `rebar3 as ci compile`、`rebar3 check`（xref、dialyzer、eunit 0 测试、ct 0 测试）在 .13 通过，OTP 28.5、rebar3 3.28。
- 锁定：cowboy 2.21.0、cowlib 2.22.0、ranch 2.4.0、gun 2.8.0、telemetry 1.4.3；test 档 proper 1.5.0、meck 1.2.0、gpb 5.0.0。
- 第三方依赖写在各 app 的 `rebar.config` 里，根 `deps` 为空；beamai_grpc 的 telemetry 列为 `optional_applications`。
- `scripts/fetch-refs.sh --with-protoc`：七个参考仓库按固定 commit 拉取（googleapis 固定在 8f60d778，只取 google/rpc），protoc 36.2 装到 `~/.cache/beamai_grpc-refs/bin`。
- 注意：rebar3 3.24 解析不了 cowboy 2.21 / gun 2.8 的版本要求，必须用 ≥ 3.25（.13 上用 mise 的 3.28）。
