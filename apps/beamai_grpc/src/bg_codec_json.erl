-module(bg_codec_json).
-moduledoc "ProtoJSON 编解码器（`application/grpc+json`），映射规则见 `bpb_json`。".
-behaviour(bg_codec).

-export([content_subtype/0, encode/2, decode/2]).

-spec content_subtype() -> binary().
content_subtype() -> <<"json">>.

-spec encode(term(), bg_codec:ctx()) -> {ok, iodata()} | {error, term()}.
encode(Msg, #{type := T, pb_module := Mod}) -> {ok, bpb_json:encode((bg_codec:pb_for(Mod, T)):to_json(Msg, T))};
encode(Msg, #{type := T}) -> beamai_protobuf:to_json(Msg, T).

-spec decode(binary(), bg_codec:ctx()) -> {ok, term()} | {error, term()}.
decode(Bin, #{type := T, pb_module := Mod}) -> {ok, (bg_codec:pb_for(Mod, T)):from_json(bpb_json:decode(Bin), T)};
decode(Bin, #{type := T}) -> beamai_protobuf:from_json(Bin, T).
