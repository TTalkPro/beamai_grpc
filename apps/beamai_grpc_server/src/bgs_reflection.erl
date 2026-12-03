-module(bgs_reflection).
-moduledoc """
`grpc.reflection.v1.ServerReflection` 与 `grpc.reflection.v1alpha.ServerReflection`（grpc-server.md §9，
grpc/doc/server-reflection.md）。服务端选项 `reflection => true` 时两个版本都注册；两版消息的字段
相同，共用这一个实现。

- 数据来自 `bpb_descriptor`（已加载的生成模块里的 FileDescriptorProto），不限于本 server 的服务；
- `list_services`：本 server 注册的服务（含 health / reflection 自己）；
- 返回文件时带上它的传递依赖：请求的文件在前且总是发，同一个流上已经发过的依赖不再发（与 grpc-go 一致）；
  依赖是否一起发可配（服务端选项 `reflection => #{deps => all | none}`，`none` 时只回请求的文件）；
- 找不到时回 `error_response`（`NOT_FOUND`），流不结束。
""".

-export([server_reflection_info/1, set_deps_mode/2]).

-doc false.
server_reflection_info(Stream) ->
    Ctx = bgs_stream_ref:ctx(Stream),
    Mode = deps_mode(bgs_ctx:server(Ctx)),
    loop(Stream, bgs_ctx:services(Ctx), Mode, #{}).

-doc "设某个 server 的依赖返回方式（`all` 发整条依赖链，`none` 只发请求的文件）。".
-spec set_deps_mode(term(), all | none) -> ok.
set_deps_mode(Server, Mode) ->
    persistent_term:put({?MODULE, deps, Server}, Mode).

-doc "某个 server 的依赖返回方式（缺省 `all`）。".
-spec deps_mode(term()) -> all | none.
deps_mode(Server) ->
    persistent_term:get({?MODULE, deps, Server}, all).

loop(Stream, Services, Mode, Sent) ->
    case bgs_stream_ref:recv(Stream) of
        {ok, Req, Stream1} ->
            {Resp, Sent1} = answer(maps:get(message_request, Req, undefined), Services, Mode, Sent),
            Msg = Resp#{valid_host => maps:get(host, Req, <<>>), original_request => Req},
            case bgs_stream_ref:send(Stream1, Msg) of
                ok -> loop(Stream1, Services, Mode, Sent1);
                Err -> Err
            end;
        eos -> ok;
        {error, _} = Err -> Err
    end.

answer({file_by_filename, Name}, _Svcs, Mode, Sent) ->
    files(Name, Mode, Sent, "file not found");
answer({file_containing_symbol, Sym}, _Svcs, Mode, Sent) ->
    case bpb_descriptor:by_symbol(Sym) of
        {ok, File} -> files(File, Mode, Sent, "symbol not found");
        error -> {not_found("symbol not found"), Sent}
    end;
answer({file_containing_extension, #{} = E}, _Svcs, Mode, Sent) ->
    case bpb_descriptor:by_extension(maps:get(containing_type, E, <<>>), maps:get(extension_number, E, 0)) of
        {ok, File} -> files(File, Mode, Sent, "extension not found");
        error -> {not_found("extension not found"), Sent}
    end;
answer({all_extension_numbers_of_type, Type}, _Svcs, _Mode, Sent) ->
    case bpb_descriptor:by_symbol(Type) of
        {ok, _} ->
            {resp({all_extension_numbers_response,
                   #{base_type_name => Type, extension_number => bpb_descriptor:extension_numbers(Type)}}),
             Sent};
        error ->
            {not_found("type not found"), Sent}
    end;
answer({list_services, _}, Svcs, _Mode, Sent) ->
    {resp({list_services_response, #{service => [#{name => S} || S <- Svcs]}}), Sent};
answer(_, _Svcs, _Mode, Sent) ->
    {resp({error_response, #{error_code => 12, error_message => <<"unimplemented request">>}}), Sent}.

files(Name, Mode, Sent, Why) ->
    case bpb_descriptor:file_with_deps(Name) of
        {ok, Fds} ->
            %% file_with_deps 依赖在前、请求的文件在最后；请求的文件总是发
            [Req | Deps] = lists:reverse(Fds),
            New = case Mode of
                      none -> [Req];
                      all -> [Req | [Fd || Fd <- Deps, not is_map_key(Fd, Sent)]]
                  end,
            {resp({file_descriptor_response, #{file_descriptor_proto => New}}),
             maps:merge(Sent, maps:from_keys(New, true))};
        error ->
            {not_found(Why), Sent}
    end.

resp(R) -> #{message_response => R}.

not_found(Why) ->
    resp({error_response, #{error_code => 5, error_message => list_to_binary(Why)}}).
