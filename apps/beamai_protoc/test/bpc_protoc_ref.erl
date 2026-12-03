-module(bpc_protoc_ref).
-moduledoc """
测试辅助：调用 protoc 产出参照 descriptor，并解码成与我们 IR 相同形状的 map。

解码器是自举的 `google_protobuf_descriptor_pb`（M4-08 起；之前用 gpb 现场编译）。
自定义选项在 protoc 的输出里是 `*Options` 消息的扩展字段，解码后在 `'$unknown'`
原始字节里，这里换成 IR 用的 gpb 形状列表（`'$unknowns'`），于是 protoc 的输出与
我们的 IR 可以直接用 `=:=` 比较。`raw_file/1` 给出单个文件的原始字节，用来逐字节对拍。
""".

-export([refs_dir/0, protoc/0, roots/0, ensure_decoder/0, descriptor_set/2, file/2,
         raw_file/1, relative/2, decode/2]).

-define(MOD, google_protobuf_descriptor_pb).

-doc "参考资料目录：`BEAMAI_GRPC_REFS`，缺省 `~/.cache/beamai_grpc-refs`。".
refs_dir() ->
    case os:getenv("BEAMAI_GRPC_REFS") of
        false -> filename:join(os:getenv("HOME"), ".cache/beamai_grpc-refs");
        Dir -> Dir
    end.

-doc "protoc 路径；不存在返回 false。".
protoc() ->
    P = filename:join([refs_dir(), "bin", "protoc"]),
    case filelib:is_regular(P) of
        true -> P;
        false -> false
    end.

-doc "protoc 的 include 根目录（与语料测试一致）；`BPC_EXTRA_ROOT` 可再加一个（排在最前）。".
roots() ->
    Extra = case os:getenv("BPC_EXTRA_ROOT") of
                false -> [];
                Dir -> [Dir]
            end,
    Extra ++ [filename:join(refs_dir(), R) || R <- ["protobuf/src", "protobuf", "grpc-proto",
                                                    "googleapis"]].

-doc "确认自举的 descriptor 模块已加载。".
ensure_decoder() ->
    {module, ?MOD} = code:ensure_loaded(?MOD),
    ok.

-doc "用自举的 descriptor 模块解码，未知字段换成 gpb 形状（与 IR 相同）。".
decode(Bin, Name) ->
    gpb_shape(?MOD:decode_msg(Bin, Name)).

%% 扩展范围内的字段（`'$extensions'`，按字段号）和未知字段都并成 gpb 的 `'$unknowns'`
gpb_shape(M) when is_map(M) ->
    M1 = maps:map(fun(_K, V) -> gpb_shape(V) end, maps:without(['$unknown', '$extensions'], M)),
    Ext = [B || {_, {raw, B}} <- lists:sort(maps:to_list(maps:get('$extensions', M, #{})))],
    case iolist_to_binary([Ext, maps:get('$unknown', M, <<>>)]) of
        <<>> -> M1;
        U -> M1#{'$unknowns' => unknowns(U)}
    end;
gpb_shape(L) when is_list(L) -> [gpb_shape(X) || X <- L];
gpb_shape(X) -> X.

unknowns(<<>>) -> [];
unknowns(Bin) ->
    {Num, WT, Field, Rest} = bpb_wire:split_field(Bin),
    {Num, WT, AfterTag} = bpb_wire:decode_tag(Field),
    U = case WT of
            varint -> {V, _} = bpb_wire:decode_varint(AfterTag), {varint, Num, V};
            i64 -> <<V:64/little, _/binary>> = AfterTag, {fixed64, Num, V};
            i32 -> <<V:32/little, _/binary>> = AfterTag, {fixed32, Num, V};
            len -> {V, _} = bpb_wire:decode_len(AfterTag), {length_delimited, Num, V};
            sgroup ->
                EndTag = bpb_wire:encode_tag(Num, egroup),
                Payload = binary:part(AfterTag, 0, byte_size(AfterTag) - byte_size(EndTag)),
                {group, Num, unknowns(Payload)}
        end,
    [U | unknowns(Rest)].

-doc """
用 protoc 编译 `RelName`（相对于某个 include 根），返回解码后的 FileDescriptorSet map。
`Extra` 是附加参数（例如 `["--retain_options", "--include_imports"]`）。
""".
descriptor_set(RelName, Extra) ->
    ensure_decoder(),
    Out = filename:join(tmp_dir(), "ref.pb"),
    Cmd = lists:flatten([protoc(), [[" -I", R] || R <- roots()],
                         " --descriptor_set_out=", Out,
                         [[" ", E] || E <- Extra], " ", RelName, " 2>&1"]),
    Port = open_port({spawn, Cmd}, [exit_status, binary, stderr_to_stdout]),
    case collect(Port, <<>>) of
        {0, _} ->
            {ok, Bin} = file:read_file(Out),
            {ok, decode(Bin, 'google.protobuf.FileDescriptorSet')};
        {_, Output} ->
            {error, Output}
    end.

-doc "只取目标文件本身的 FileDescriptorProto（`--retain_options`）。".
file(RelName, Extra) ->
    case descriptor_set(RelName, ["--retain_options" | Extra]) of
        {ok, #{file := Files}} -> {ok, lists:last(Files)};
        Err -> Err
    end.

-doc "protoc 产出的单个文件 FileDescriptorProto 的原始字节（带 `--retain_options`）。".
raw_file(RelName) ->
    Out = filename:join(tmp_dir(), "raw.pb"),
    Cmd = lists:flatten([protoc(), [[" -I", R] || R <- roots()], " --retain_options",
                         " --descriptor_set_out=", Out, " ", RelName, " 2>&1"]),
    Port = open_port({spawn, Cmd}, [exit_status, binary, stderr_to_stdout]),
    case collect(Port, <<>>) of
        {0, _} ->
            {ok, Bin} = file:read_file(Out),
            {ok, last_file(Bin, none)};
        {_, Output} -> {error, Output}
    end.

%% FileDescriptorSet：字段 1 重复
last_file(<<>>, Last) -> Last;
last_file(Bin, _) ->
    {1, len, AfterTag} = bpb_wire:decode_tag(Bin),
    {F, Rest} = bpb_wire:decode_len(AfterTag),
    last_file(Rest, F).

-doc "取最长匹配的根目录，得到 protoc 认的相对名。".
relative(File, Roots) ->
    Matching = [R || R <- Roots, lists:prefix(R ++ "/", File)],
    Root = lists:last(lists:sort(fun(A, B) -> length(A) =< length(B) end, Matching)),
    lists:nthtail(length(Root) + 1, File).

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, S}} -> {S, Acc}
    end.

tmp_dir() ->
    D = filename:join(case os:getenv("TMPDIR") of false -> "/tmp"; T -> T end,
                      "bpc_protoc_ref_" ++ os:getpid()),
    ok = filelib:ensure_path(D),
    D.
