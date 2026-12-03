-module(bpb_utf8).
-moduledoc """
UTF-8 校验。

string 字段是否校验由解析后的 `utf8_validation` 特性决定（VERIFY / NONE），
判断在代码生成阶段完成；本模块只提供校验本身。
合法性按 Unicode 标准：拒绝过长编码、代理区（U+D800..U+DFFF）、超过 U+10FFFF 的码点。
""".

-export([valid/1, check/2]).

-doc "是否是合法 UTF-8。".
-spec valid(binary()) -> boolean().
valid(Bin) when is_binary(Bin) ->
    ascii(Bin) orelse
        case unicode:characters_to_binary(Bin, utf8, utf8) of
            Out when is_binary(Out) -> true;
            _ -> false
        end.

%% 纯 ASCII 的快速路径：逐 8 字节检查最高位。
ascii(<<W:64, R/binary>>) when W band 16#8080808080808080 =:= 0 -> ascii(R);
ascii(<<C, R/binary>>) when C < 128 -> ascii(R);
ascii(<<>>) -> true;
ascii(_) -> false.

-doc "校验通过返回原值，否则抛 `error({protobuf_decode, invalid_utf8, #{field => Field}})`。".
-spec check(binary(), term()) -> binary().
check(Bin, Field) ->
    case valid(Bin) of
        true -> Bin;
        false -> bpb_wire:decode_error(invalid_utf8, #{field => Field})
    end.
