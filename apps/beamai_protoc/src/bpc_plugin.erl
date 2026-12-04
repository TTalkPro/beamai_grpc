-module(bpc_plugin).
-moduledoc """
protoc 插件模式（`protoc-gen-beamai`，designs/protoc.md §9）：protoc 把 `CodeGeneratorRequest`
写到插件的 stdin，插件把生成的代码放进 `CodeGeneratorResponse` 写回 stdout。

与直接跑 `beamai_protoc` 的区别只在于**输入从哪来**：protoc 已经把 .proto 解析、链接、解释过选项，
请求里带的是 `FileDescriptorProto`；本模块把它们当作 IR（形状与 `bpc_ir` 一致）直接送去生成代码，
不再走解析、链接、选项解释这几步。特性（presence / packed / utf8 校验等）仍由 `bpc_features`
按 descriptor 里的信息解析一遍，所以生成结果与直接编译一致。

插件参数（protoc 的 `--beamai_out=<参数>:<输出目录>` 里的那部分，逗号分隔）：

- `module_name_prefix` / `module_name_suffix` / `module_name`（`by_file` | `by_package`）；
- `grpc`（`server` | `client` | `both`；`grpc=server,client` 也行）：同时生成 gRPC 桩；
- `oneof`（`tagged` | `flat`）、`no_json`、`no_unknown`；
- `msg_format`（`maps` 缺省 | `records` | `native_records`）。

限制：editions 文件依赖 `FeatureSet` 的解析，`descriptor.proto` 里的默认值表来自内置 proto；
自定义特性（`FeatureSet` 的扩展）不解析。
""".

-export([main/1, run/1, generate/1]).

-define(REQ, 'google.protobuf.compiler.CodeGeneratorRequest').
-define(RESP, 'google.protobuf.compiler.CodeGeneratorResponse').

%%====================================================================
%% 入口

-doc "escript 入口：读 stdin 的请求，写 stdout 的响应。".
-spec main([string()]) -> no_return().
main(_Args) ->
    Bin = read_stdin(),
    Resp = run(Bin),
    {ok, Out} = file:open("/dev/stdout", [write, binary, raw]),
    ok = file:write(Out, Resp),
    _ = file:close(Out),
    halt(0).

-doc "处理一个请求（字节），返回响应字节。".
-spec run(binary()) -> binary().
run(Bin) ->
    Req = google_protobuf_plugin_pb:decode_msg(Bin, ?REQ),
    Resp0 = case generate(Req) of
                {ok, Files} -> #{'file' => Files};
                {error, Why} -> #{'error' => unicode:characters_to_binary(Why)}
            end,
    Resp = maps:merge(Resp0, supported_features()),
    iolist_to_binary(google_protobuf_plugin_pb:encode_msg(Resp, ?RESP)).

-doc """
响应里声明的能力：proto3 `optional` 与 editions（窗口同直接编译：`EDITION_PROTO2` ～
`EDITION_2026`）。不声明的话 protoc 直接拒绝含 proto3 optional 的文件和所有 editions 文件。
""".
-spec supported_features() -> map().
supported_features() ->
    Feature = 'google.protobuf.compiler.CodeGeneratorResponse.Feature',
    Edition = 'google.protobuf.Edition',
    #{'supported_features' =>
          google_protobuf_plugin_pb:enum_value(Feature, 'FEATURE_PROTO3_OPTIONAL')
          bor google_protobuf_plugin_pb:enum_value(Feature, 'FEATURE_SUPPORTS_EDITIONS'),
      'minimum_edition' => google_protobuf_descriptor_pb:enum_value(Edition, 'EDITION_PROTO2'),
      'maximum_edition' => google_protobuf_descriptor_pb:enum_value(Edition, 'EDITION_2026')}.

%%====================================================================
%% 生成

-doc """
按请求生成代码。返回 `{ok, Files}`（`Files` 是 `CodeGeneratorResponse.file` 的列表）或
`{error, Reason}`。
""".
-spec generate(map()) -> {ok, [map()]} | {error, binary()}.
generate(Req) ->
    try
        Opts = opts(maps:get('parameter', Req, <<>>)),
        Files = maps:get('proto_file', Req, []),
        ToGen = maps:get('file_to_generate', Req, []),
        Result = prepare(Files),
        Outs = [out(F, Result, Opts) || F <- ToGen],
        {ok, lists:append(Outs)}
    catch
        throw:{plugin_error, Why} ->
            {error, unicode:characters_to_binary(Why)}
    end.

%% protoc 给的 FileDescriptorProto 就是 IR 的形状（`bpc_ir` 与 descriptor.proto 同形）
prepare(Files) ->
    Irs0 = maps:from_list([{maps:get('name', F), strip_source(F)} || F <- Files]),
    %% 特性缺省值来自 descriptor.proto（内置 proto 里就有）
    Inc = bpc_imports:builtin_dir(),
    {ok, Desc, _} = bpc_front:compile([<<"google/protobuf/descriptor.proto">>],
                                       #{include_paths => [Inc]}),
    DescIrs = maps:get(irs, Desc),
    Index = lists:foldl(fun({_N, Ir}, Acc) -> bpc_options:index_file(Ir, Acc) end,
                         bpc_options:index(DescIrs),
                         maps:to_list(Irs0)),
    All = maps:merge(DescIrs, Irs0),
    Ctx = bpc_features:new(Index, All),
    Resolved = maps:from_list(
                 [{N, element(1, bpc_features:resolve(Ir, #{}, Ctx))}
                  || {N, Ir} <- maps:to_list(All)]),
    Locs = maps:merge(maps:get(locs, Desc), maps:from_list([{N, #{}} || N <- maps:keys(Irs0)])),
    #{irs => All, resolved => Resolved, files => #{}, locs => Locs,
      order => maps:keys(All)}.

%% protoc 会带上 source_code_info，我们的 IR 里没有这个东西（也不进生成的 descriptor）
strip_source(F) ->
    maps:remove('source_code_info', F).

out(File, Result, Opts) ->
    GOpts = maps:with([module_name_prefix, module_name_suffix, module_name, oneof,
                       preserve_unknown, json, msg_format], Opts),
    #{module := Mod, erl := Erl, hrl := Hrl} = bpc_gen_erl:generate(File, Result, GOpts),
    Base = #{name => unicode:characters_to_binary(atom_to_list(Mod) ++ ".erl"),
             content => unicode:characters_to_binary(Erl)},
    HrlFile = #{name => unicode:characters_to_binary(atom_to_list(Mod) ++ ".hrl"),
                content => unicode:characters_to_binary(Hrl)},
    Grpc = case maps:get(grpc, Opts, []) of
               [] -> [];
               Which ->
                   Model = bpc_gen_erl:model(File, Result, GOpts#{descriptor => none}),
                   [#{name => unicode:characters_to_binary(atom_to_list(SMod) ++ ".erl"),
                      content => unicode:characters_to_binary(Text)}
                    || {SMod, Text} <- bpc_gen_grpc:generate(Model, Which)]
           end,
    [Base, HrlFile | Grpc].

%%====================================================================
%% 参数

opts(Param) ->
    Parts = [string:trim(P) || P <- string:split(unicode:characters_to_list(Param), ",", all)],
    element(1, lists:foldl(fun opt_part/2, {#{}, none}, [P || P <- Parts, P =/= ""])).

%% 参数整体按逗号分段，所以 `grpc=server,client` 的 `client` 单独成段：
%% 紧跟在 grpc 后面的裸 `server` / `client` 并进 grpc
opt_part(P, {Acc, "grpc"}) when P =:= "server"; P =:= "client" ->
    {Acc#{grpc => lists:usort([list_to_atom(P) | maps:get(grpc, Acc)])}, "grpc"};
opt_part(P, {Acc, _Last}) ->
    case string:split(P, "=", leading) of
        [K, V] -> {opt(K, V, Acc), K};
        [K] -> {opt(K, "true", Acc), none}
    end.

opt("module_name_prefix", V, Acc) -> Acc#{module_name_prefix => V};
opt("module_name_suffix", V, Acc) -> Acc#{module_name_suffix => V};
opt("module_name", "by_file", Acc) -> Acc#{module_name => by_file};
opt("module_name", "by_package", Acc) -> Acc#{module_name => by_package};
opt("oneof", "tagged", Acc) -> Acc#{oneof => tagged};
opt("oneof", "flat", Acc) -> Acc#{oneof => flat};
opt("msg_format", "maps", Acc) -> Acc#{msg_format => maps};
opt("msg_format", "records", Acc) -> Acc#{msg_format => records};
opt("msg_format", "native_records", Acc) -> Acc#{msg_format => native_records};
opt("no_json", _, Acc) -> Acc#{json => false};
opt("no_unknown", _, Acc) -> Acc#{preserve_unknown => false};
opt("grpc", V, Acc) ->
    Acc#{grpc => case V of
                     "server" -> [server];
                     "client" -> [client];
                     "both" -> [server, client];
                     _ -> throw({plugin_error, "unknown option: grpc=" ++ V})
                 end};
opt(K, _V, _Acc) -> throw({plugin_error, "unknown option: " ++ K}).

%%====================================================================
%% stdin

read_stdin() ->
    {ok, Dev} = file:open("/dev/stdin", [read, binary, raw]),
    Bin = read_all(Dev, <<>>),
    _ = file:close(Dev),
    Bin.

read_all(Dev, Acc) ->
    case file:read(Dev, 65536) of
        {ok, Bin} -> read_all(Dev, <<Acc/binary, Bin/binary>>);
        eof -> Acc;
        {error, _} -> Acc
    end.
