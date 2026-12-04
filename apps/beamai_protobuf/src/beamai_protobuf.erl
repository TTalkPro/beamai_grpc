-module(beamai_protobuf).
-moduledoc """
门面：按消息全限定名找到生成模块后转调。解码 / 编码错误转成 `{error, Reason}`。
""".

-export([encode/2, encode/3, decode/2, decode/3, merge/3, verify/2, module_for/1]).
-export([to_json/2, to_json/3, from_json/2, from_json/3, to_text/2, to_text/3, from_text/2, from_text/3]).

-doc "编码；返回 `{ok, iodata()}` 或 `{error, Reason}`。".
-spec encode(map(), atom()) -> {ok, iodata()} | {error, term()}.
encode(Msg, Name) -> encode(Msg, Name, []).

-doc "同 `encode/2`，带选项（`deterministic`）。".
-spec encode(map(), atom(), list() | map()) -> {ok, iodata()} | {error, term()}.
encode(Msg, Name, Opts) ->
    with_module(Name, fun(Mod) ->
                              try {ok, Mod:encode_msg(Msg, Name, Opts)}
                              catch error:{protobuf_encode, R, C} -> {error, {R, C}}
                              end
                      end).

-doc "解码；返回 `{ok, map()}` 或 `{error, Reason}`。".
-spec decode(binary(), atom()) -> {ok, map()} | {error, term()}.
decode(Bin, Name) -> decode(Bin, Name, []).

-doc "同 `decode/2`，带选项（`max_depth`、`discard_unknown`、`check_required`）。".
-spec decode(binary(), atom(), list() | map()) -> {ok, map()} | {error, term()}.
decode(Bin, Name, Opts) ->
    with_module(Name, fun(Mod) ->
                              try {ok, Mod:decode_msg(Bin, Name, Opts)}
                              catch error:{protobuf_decode, R, C} -> {error, {R, C}}
                              end
                      end).

-doc "合并两条同类消息（B 覆盖 / 追加到 A）。".
-spec merge(map(), map(), atom()) -> map().
merge(A, B, Name) ->
    {ok, Mod} = module(Name),
    Mod:merge_msgs(A, B, Name).

-doc "校验消息形状。".
-spec verify(term(), atom()) -> ok | {error, term()}.
verify(Msg, Name) ->
    with_module(Name, fun(Mod) -> Mod:verify_msg(Msg, Name) end).

-doc "消息 → JSON 文本（选项见 `bpb_json`）。".
-spec to_json(map(), atom()) -> {ok, binary()} | {error, term()}.
to_json(Msg, Name) -> to_json(Msg, Name, []).

-doc "同 `to_json/2`，带选项。".
-spec to_json(map(), atom(), list() | map()) -> {ok, binary()} | {error, term()}.
to_json(Msg, Name, Opts) ->
    with_module(Name, fun(Mod) ->
                              try {ok, iolist_to_binary(bpb_json:encode(Mod:to_json(Msg, Name, Opts)))}
                              catch error:{protobuf_json, R, C} -> {error, {R, C}}
                              end
                      end).

-doc "JSON 文本 → 消息。".
-spec from_json(iodata(), atom()) -> {ok, map()} | {error, term()}.
from_json(Json, Name) -> from_json(Json, Name, []).

-doc "同 `from_json/2`，带选项（`ignore_unknown`）。".
-spec from_json(iodata(), atom(), list() | map()) -> {ok, map()} | {error, term()}.
from_json(Json, Name, Opts) ->
    with_module(Name, fun(Mod) ->
                              try {ok, Mod:from_json(bpb_json:decode(Json), Name, Opts)}
                              catch error:{protobuf_json, R, C} -> {error, {R, C}}
                              end
                      end).

-doc "消息 → 文本格式（选项见 `bpb_text`）。".
-spec to_text(map(), atom()) -> {ok, binary()} | {error, term()}.
to_text(Msg, Name) -> to_text(Msg, Name, []).

-doc "同 `to_text/2`，带选项（`single_line`、`print_unknown`）。".
-spec to_text(map(), atom(), list() | map()) -> {ok, binary()} | {error, term()}.
to_text(Msg, Name, Opts) ->
    with_module(Name, fun(Mod) ->
                              try {ok, iolist_to_binary(Mod:to_text(Msg, Name, Opts))}
                              catch error:{protobuf_text, R, C} -> {error, {R, C}}
                              end
                      end).

-doc "文本格式 → 消息。".
-spec from_text(iodata(), atom()) -> {ok, map()} | {error, term()}.
from_text(Text, Name) -> from_text(Text, Name, []).

-doc "同 `from_text/2`，带选项（目前没有解析选项）。".
-spec from_text(iodata(), atom(), list() | map()) -> {ok, map()} | {error, term()}.
from_text(Text, Name, Opts) ->
    with_module(Name, fun(Mod) ->
                              try {ok, Mod:from_text(Text, Name, Opts)}
                              catch error:{protobuf_text, R, C} -> {error, {R, C}}
                              end
                      end).

-doc "消息全名 → 生成模块。".
-spec module_for(atom()) -> {ok, module()} | error.
module_for(Name) -> module(Name).

module(Name) -> bpb_registry:lookup(Name).

with_module(Name, F) ->
    case module(Name) of
        {ok, Mod} -> F(Mod);
        error -> {error, {unknown_message, Name}}
    end.
