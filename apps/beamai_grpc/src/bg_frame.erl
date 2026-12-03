-module(bg_frame).
-moduledoc """
Length-Prefixed-Message（PROTOCOL-HTTP2.md）：`Compressed-Flag(1) Message-Length(4, 大端) Message`。

接收（`new/1` + `push/2` + `finish/1`）：DATA 帧边界与消息边界无关，按字节增量拆。
- 读到 5 字节头部就先检查声明的长度，超过 `max_recv` **立刻**报 `resource_exhausted`，
  不等数据收完（grpcbox 没做这一点）；
- 压缩标志为 1 而本流没有协商 `grpc-encoding`（identity）报 `internal`；标志不是 0/1 也报 `internal`；
- 解压时限制产出（`bg_compress:decompress/3`），超过上限报 `resource_exhausted`；
- 长消息分多块到达时先攒成列表，凑齐后拼一次，避免反复拷贝。

发送（`encode/2`）：按需压缩，检查 `max_send`（按未压缩大小）。

错误都是 `beamai_grpc:grpc_error()`。
""".

-export([new/0, new/1, push/2, finish/1, encode/1, encode/2, default_max_recv/0]).

-export_type([state/0]).

-define(DEFAULT_MAX_RECV, 4194304).
-define(MAX_LEN, 4294967295).

-opaque state() :: #{max := non_neg_integer() | infinity, encoding := binary(), flags := boolean(),
                     buf := binary(), need := undefined | {0 | 1, non_neg_integer()},
                     acc := [binary()], got := non_neg_integer()}.

-doc "缺省接收上限 4 MiB（与 grpc-go 一致）。".
-spec default_max_recv() -> pos_integer().
default_max_recv() -> ?DEFAULT_MAX_RECV.

-spec new() -> state().
new() -> new(#{}).

-doc """
`max_recv`（缺省 4 MiB，可为 `infinity`）、`encoding`（本流的 `grpc-encoding`，缺省 identity）、
`flags`（缺省 false；true 时 `push/2` 给出 `{Compressed, Msg}`，Compressed 是这条消息的压缩标志）。
""".
-spec new(#{max_recv => non_neg_integer() | infinity, encoding => binary(), flags => boolean()}) -> state().
new(Opts) ->
    #{max => maps:get(max_recv, Opts, ?DEFAULT_MAX_RECV),
      encoding => maps:get(encoding, Opts, <<"identity">>),
      flags => maps:get(flags, Opts, false),
      buf => <<>>, need => undefined, acc => [], got => 0}.

-doc "喂入一段字节，返回凑齐的完整消息（已解压；`flags` 时是 `{Compressed, Msg}`）。".
-spec push(binary(), state()) ->
    {ok, [binary() | {boolean(), binary()}], state()} | {error, beamai_grpc:grpc_error()}.
push(Data, #{need := undefined, buf := Buf} = St) ->
    parse(<<Buf/binary, Data/binary>>, St#{buf := <<>>}, []);
push(Data, #{need := {Flag, Len}, acc := Acc, got := Got} = St) ->
    Got1 = Got + byte_size(Data),
    case Got1 < Len of
        true -> {ok, [], St#{acc := [Data | Acc], got := Got1}};
        false ->
            <<Payload:Len/binary, Rest/binary>> = iolist_to_binary(lists:reverse(Acc, [Data])),
            St1 = St#{need := undefined, acc := [], got := 0},
            case message(Flag, Payload, St1) of
                {ok, Msg} -> parse(Rest, St1, [Msg]);
                Err -> Err
            end
    end.

parse(<<Flag, _:32, _/binary>>, _St, _Out) when Flag > 1 ->
    {error, internal(io_lib:format("invalid compressed flag ~b", [Flag]))};
parse(<<_Flag, Len:32, _/binary>>, #{max := Max}, _Out) when Len > Max ->
    {error, #{status => resource_exhausted,
              message => iolist_to_binary(io_lib:format("received message larger than max (~b vs. ~b)", [Len, Max]))}};
parse(<<Flag, Len:32, Rest/binary>>, St, Out) ->
    case Rest of
        <<Payload:Len/binary, More/binary>> ->
            case message(Flag, Payload, St) of
                {ok, Msg} -> parse(More, St, [Msg | Out]);
                Err -> Err
            end;
        _ ->
            {ok, lists:reverse(Out), St#{need := {Flag, Len}, acc := [Rest], got := byte_size(Rest)}}
    end;
parse(Partial, St, Out) ->
    {ok, lists:reverse(Out), St#{buf := Partial}}.

message(Flag, Payload, #{flags := true} = St) ->
    case message1(Flag, Payload, St) of
        {ok, Msg} -> {ok, {Flag =:= 1, Msg}};
        Err -> Err
    end;
message(Flag, Payload, St) -> message1(Flag, Payload, St).

message1(0, Payload, _St) -> {ok, Payload};
message1(1, _Payload, #{encoding := <<"identity">>}) ->
    {error, internal("compressed flag set but no grpc-encoding was negotiated")};
message1(1, Payload, #{encoding := Enc, max := Max}) ->
    case bg_compress:decompress(Enc, Payload, Max) of
        {ok, Msg} -> {ok, Msg};
        {error, too_large} ->
            {error, #{status => resource_exhausted,
                      message => iolist_to_binary(io_lib:format("decompressed message larger than max (~p)", [Max]))}};
        {error, unsupported} ->
            {error, internal(["unsupported grpc-encoding ", Enc])};
        {error, {decompress, Why}} ->
            {error, internal(io_lib:format("failed to decompress message (~ts): ~0tp", [Enc, Why]))}
    end.

internal(Msg) -> #{status => internal, message => iolist_to_binary(Msg)}.

-doc "流结束（END_STREAM）时调用：缓冲里还有半条消息就是 `internal`。".
-spec finish(state()) -> ok | {error, beamai_grpc:grpc_error()}.
finish(#{need := undefined, buf := <<>>}) -> ok;
finish(_) -> {error, internal("stream ended in the middle of a message")}.

-spec encode(iodata()) -> {ok, iodata()} | {error, beamai_grpc:grpc_error()}.
encode(Msg) -> encode(Msg, #{}).

-doc """
组帧。`compress`：算法名（缺省 / `identity` 不压缩）；`max_send`：未压缩大小上限
（缺省 `infinity`），超过时 `resource_exhausted`。
""".
-spec encode(iodata(), #{compress => binary() | identity, max_send => non_neg_integer() | infinity}) ->
    {ok, iodata()} | {error, beamai_grpc:grpc_error()}.
encode(Msg, Opts) ->
    Size = iolist_size(Msg),
    Max = maps:get(max_send, Opts, infinity),
    case Size > Max of
        true ->
            {error, #{status => resource_exhausted,
                      message => iolist_to_binary(io_lib:format("trying to send message larger than max (~b vs. ~b)", [Size, Max]))}};
        false ->
            {Flag, Payload} = case maps:get(compress, Opts, identity) of
                                  C when C =:= identity; C =:= <<"identity">> -> {0, Msg};
                                  Alg -> {1, bg_compress:compress(Alg, Msg)}
                              end,
            Len = iolist_size(Payload),
            case Len > ?MAX_LEN of
                true -> {error, #{status => resource_exhausted, message => <<"message too large for gRPC framing">>}};
                false -> {ok, [<<Flag, Len:32>>, Payload]}
            end
    end.
