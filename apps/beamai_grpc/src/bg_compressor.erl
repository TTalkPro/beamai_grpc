-module(bg_compressor).
-moduledoc """
自定义压缩算法的 behaviour（grpc-common.md §1、§5）。实现后用 `bg_compress:register/1`
登记；算法名按二进制完整比对，不转原子。

`decompress/2` 必须遵守产出上限：产出超过 `Max` 字节就停下并返回 `{error, too_large}`，
不要先全部解压再检查（防压缩炸弹）。
""".

-callback name() -> binary().
-callback compress(iodata()) -> iodata().
-callback decompress(binary(), Max :: non_neg_integer() | infinity) ->
    {ok, binary()} | {error, too_large | term()}.
