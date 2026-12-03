-module(bg_message).
-moduledoc """
`grpc-message` 的百分号编码（PROTOCOL-HTTP2.md "Status-Message"）：消息是 UTF-8，
`%x20-24 / %x26-7E` 原样，其余字节（含 `%`）写成 `%XX`（大写十六进制）。

解码时遇到非法的 `%` 序列原样保留，不报错、不丢消息（规范要求 MUST NOT error）。
""".

-export([encode/1, decode/1]).

-doc "编码；输入可以是任意 unicode chardata。".
-spec encode(unicode:chardata()) -> binary().
encode(Msg) when is_binary(Msg) -> enc(Msg, <<>>);
encode(Msg) ->
    case unicode:characters_to_binary(Msg) of
        B when is_binary(B) -> enc(B, <<>>);
        _ -> erlang:error(badarg, [Msg])
    end.

enc(<<C, R/binary>>, Acc) when C >= 16#20, C =< 16#7E, C =/= $% -> enc(R, <<Acc/binary, C>>);
enc(<<C, R/binary>>, Acc) -> enc(R, <<Acc/binary, $%, (hex(C bsr 4)), (hex(C band 15))>>);
enc(<<>>, Acc) -> Acc.

hex(N) when N < 10 -> $0 + N;
hex(N) -> $A + N - 10.

-doc "解码；合法的 `%XX`（大小写都接受）还原，其余原样。".
-spec decode(binary()) -> binary().
decode(B) -> dec(B, <<>>).

dec(<<$%, H, L, R/binary>>, Acc) ->
    case {unhex(H), unhex(L)} of
        {Hi, Lo} when is_integer(Hi), is_integer(Lo) -> dec(R, <<Acc/binary, (Hi * 16 + Lo)>>);
        _ -> dec(<<H, L, R/binary>>, <<Acc/binary, $%>>)
    end;
dec(<<C, R/binary>>, Acc) -> dec(R, <<Acc/binary, C>>);
dec(<<>>, Acc) -> Acc.

unhex(C) when C >= $0, C =< $9 -> C - $0;
unhex(C) when C >= $a, C =< $f -> C - $a + 10;
unhex(C) when C >= $A, C =< $F -> C - $A + 10;
unhex(_) -> false.
