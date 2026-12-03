# protobuf 基准（M4-10）

运行：`rebar3 as test compile`，然后
`erl -noshell -pa _build/test/lib/*/ebin -pa _build/test/lib/*/test -eval "bpc_bench:run(), halt()."`
（脚本 `apps/beamai_protoc/test/bpc_bench.erl`）。

环境（2026-12-03）：i9-13900H，OTP 28，gpb 5.0.0（`maps, strings_as_binaries, use_packages`）。
.13 是共享机，跑时负载约 3～5，数字只看量级和相对比例。

## 生成

| 文件 | 前端 | 生成 | erlc | 行数 | beam | gpb 生成+编译 | gpb beam |
|---|---|---|---|---|---|---|---|
| unittest_enormous_descriptor.proto | 0.17 s | 3.05 s | 19.3 s | 44681 | 654 KiB | 17.5 s | 1324 KiB |
| descriptor.proto | 0.01 s | 0.15 s | 1.25 s | 6565 | 154 KiB | 2.87 s | 343 KiB |

- beam 大小约是 gpb 的一半；总时间与 gpb 相当，大头在 erlc（生成代码本身 3 s，主要花在
  erl_prettypr 排版上）。

## 吞吐（单进程，每秒次数）

| 消息 | 编码 ours | 编码 gpb | 解码 ours | 解码 gpb | 字节 |
|---|---|---|---|---|---|
| p3.Scalars（全部标量类型） | 668k | 723k | 638k | 1237k | 139 |
| p3.Lists（packed，每个 1000 元素） | 10.1k | 8.2k | 7.6k | 10.5k | 29560 |
| p3.Holder（map + 嵌套） | 47.8k | 39.9k | 34.9k | 60.1k | 1082 |
| p2.Tree（group、oneof，4 层） | 61.0k | 73.2k | 90.6k | 128.1k | 535 |

- 编码与 gpb 持平（±20%）。
- 解码是 gpb 的 0.5～0.7 倍。原因：我们每读一个字段做一次 map 更新（`A#{k => V}`），
  收尾再 `maps:merge` 零值；gpb 把字段放在函数参数里，最后一次性构造 map，另外 varint
  读取完全内联在函数头里，不返回元组。
- 本轮已做的优化：tag 写进函数头匹配（保持二进制匹配上下文）、`` 展开到 4 字节、
  packed 编码在一个二进制上追加、packed 解码 1 字节 varint 与定长类型走快速子句、
  `` / `` 改算术。packed 编码由 0.14× 提到 1.2×，packed 解码由 0.6× 提到 0.7×。
- 未做：字段放进函数参数（字段多的消息要分组，参数上限 255）、值的 varint 内联。
  留作后续（tasks/M12-later.md）。
