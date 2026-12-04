-module(bg_compress).
-moduledoc """
压缩注册表与协商（compression.md，grpc-common.md §5）。

- 内置 `identity`、`gzip`（RFC 1952）、`deflate`（zlib 格式，RFC 1950，与 HTTP 的 deflate
  一致）；自定义算法实现 `bg_compressor` 后 `register/1`；
- 解压是流式的（`zlib:safeInflate`），每产出一块就累计长度，超过上限即中止；
- 算法名只按二进制比对，从不转原子；
- 协商：`choose/2` 只在对方 accept 列表里有时才用想要的算法，否则退回 identity；
  还不知道对方列表（客户端第一个请求）时可以直接用。
""".

-export([names/0, is_supported/1, register/1, unregister/1,
         compress/2, decompress/3, accept_header/0, accept_header/1, parse_accept/1, choose/2]).

-define(KEY, {?MODULE, custom}).
-define(ACCEPT_KEY, {?MODULE, accept}).
-define(BUILTIN, [<<"identity">>, <<"gzip">>, <<"deflate">>]).

-doc "已支持的算法名：内置在前，自定义按登记顺序。".
-spec names() -> [binary()].
names() -> ?BUILTIN ++ [N || {N, _} <- custom()].

-spec is_supported(binary()) -> boolean().
is_supported(Name) -> lists:member(Name, ?BUILTIN) orelse lists:keymember(Name, 1, custom()).

-doc "登记自定义算法（模块实现 `bg_compressor`）；不能覆盖内置算法。".
-spec register(module()) -> ok | {error, builtin}.
register(Mod) ->
    Name = Mod:name(),
    case lists:member(Name, ?BUILTIN) of
        true -> {error, builtin};
        false ->
            persistent_term:put(?KEY, lists:keystore(Name, 1, custom(), {Name, Mod})),
            refresh_accept(),
            ok
    end.

-spec unregister(binary()) -> ok.
unregister(Name) ->
    persistent_term:put(?KEY, lists:keydelete(Name, 1, custom())),
    refresh_accept(),
    ok.

custom() -> persistent_term:get(?KEY, []).

-doc "压缩。算法不支持时抛 `{bg_compress, {unsupported, Name}}`。".
-spec compress(binary(), iodata()) -> iodata().
compress(<<"identity">>, Data) -> Data;
compress(<<"gzip">>, Data) -> zlib:gzip(Data);
compress(<<"deflate">>, Data) -> zlib:compress(Data);
compress(Name, Data) ->
    case lists:keyfind(Name, 1, custom()) of
        {_, Mod} -> Mod:compress(Data);
        false -> erlang:error({bg_compress, {unsupported, Name}})
    end.

-doc "解压，产出不超过 Max 字节。".
-spec decompress(binary(), binary(), non_neg_integer() | infinity) ->
    {ok, binary()} | {error, too_large | unsupported | {decompress, term()}}.
decompress(<<"identity">>, Bin, Max) -> limit(Bin, Max);
decompress(<<"gzip">>, Bin, Max) -> inflate(Bin, 16 + 15, Max);
decompress(<<"deflate">>, Bin, Max) -> inflate(Bin, 15, Max);
decompress(Name, Bin, Max) ->
    case lists:keyfind(Name, 1, custom()) of
        {_, Mod} ->
            case Mod:decompress(Bin, Max) of
                {ok, Out} -> limit(Out, Max);
                {error, too_large} -> {error, too_large};
                {error, Why} -> {error, {decompress, Why}}
            end;
        false -> {error, unsupported}
    end.

limit(Bin, Max) when byte_size(Bin) > Max -> {error, too_large};
limit(Bin, _) -> {ok, Bin}.

inflate(Bin, WBits, Max) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, WBits),
        inflate_loop(Z, zlib:safeInflate(Z, Bin), [], 0, Max)
    catch
        error:Why -> {error, {decompress, Why}}
    after
        zlib:close(Z)
    end.

inflate_loop(Z, {Tag, Out}, Acc, N0, Max) ->
    N = N0 + iolist_size(Out),
    if
        N > Max -> {error, too_large};
        Tag =:= finished ->
            %% safeInflate 在输入用完时也报 finished；inflateEnd 确认流真的结束了（截断时抛 data_error）
            ok = zlib:inflateEnd(Z),
            {ok, iolist_to_binary(lists:reverse(Acc, Out))};
        Out =:= [] -> {error, {decompress, truncated}};
        true -> inflate_loop(Z, zlib:safeInflate(Z, []), [Out | Acc], N, Max)
    end;
inflate_loop(_Z, {need_dictionary, _, _}, _Acc, _N, _Max) ->
    {error, {decompress, need_dictionary}}.

-doc "`grpc-accept-encoding` 的值：全部已支持的算法。".
-spec accept_header() -> binary().
accept_header() ->
    %% 缓存带着算它时的自定义算法表：与当前的表不同（还没算过，或与 register/1 并发时写进了旧值）
    %% 就重算，所以不会一直停在旧值上
    Custom = custom(),
    case persistent_term:get(?ACCEPT_KEY, undefined) of
        {Custom, H} -> H;
        _ -> refresh_accept(Custom)
    end.

%% 登记 / 注销之后重算（很少发生）
refresh_accept() -> _ = refresh_accept(custom()), ok.

refresh_accept(Custom) ->
    H = accept_header(names()),
    persistent_term:put(?ACCEPT_KEY, {Custom, H}),
    H.

-spec accept_header([binary()]) -> binary().
accept_header(Names) -> iolist_to_binary(lists:join(<<",">>, Names)).

-doc "解析 `grpc-accept-encoding`（逗号分隔，去空白，丢空项）。".
-spec parse_accept(binary() | undefined) -> [binary()].
parse_accept(undefined) -> [];
parse_accept(B) ->
    [T || P <- binary:split(B, <<",">>, [global]), T <- [bg_metadata:trim(P)], T =/= <<>>].

-doc """
选发送用的算法：想要的算法已支持、并且对方 accept 列表里有（或还不知道对方列表）时用它，
否则 identity。
""".
-spec choose(binary() | identity | undefined, [binary()] | undefined) -> binary().
choose(Want, _) when Want =:= identity; Want =:= undefined; Want =:= <<"identity">> -> <<"identity">>;
choose(Want, Peer) ->
    case is_supported(Want) andalso (Peer =:= undefined orelse lists:member(Want, Peer)) of
        true -> Want;
        false -> <<"identity">>
    end.
