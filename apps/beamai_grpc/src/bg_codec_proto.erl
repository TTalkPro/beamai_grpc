-module(bg_codec_proto).
-moduledoc "protobuf 二进制编解码器（`application/grpc`、`application/grpc+proto`）。".
-behaviour(bg_codec).

-export([content_subtype/0, encode/2, decode/2]).

-spec content_subtype() -> binary().
content_subtype() -> <<"proto">>.

-spec encode(term(), bg_codec:ctx()) -> {ok, iodata()} | {error, term()}.
encode(Msg, #{type := T, pb_module := Mod}) -> {ok, (bg_codec:pb_for(Mod, T)):encode_msg(Msg, T)};
encode(Msg, #{type := T}) -> beamai_protobuf:encode(Msg, T).

-spec decode(binary(), bg_codec:ctx()) -> {ok, term()} | {error, term()}.
decode(Bin, #{type := T, pb_module := Mod}) -> {ok, (bg_codec:pb_for(Mod, T)):decode_msg(Bin, T)};
decode(Bin, #{type := T}) -> beamai_protobuf:decode(Bin, T).
