-module(beamai_conformance).
-moduledoc """
protobuf conformance 的被测程序（M5-04）。由 `scripts/conformance.sh run` 调用：

1. `build(Src, Out)`：用我们的编译器把 protobuf 源码里的 `conformance.proto` 与各
   `test_messages_*.proto` 生成、编译到 `Out` 旁边的 `gen/`，再写出启动脚本 `Out`；
2. runner 启动 `Out`，进程跑 `main/0`：从 stdin 读一条条
   `<4 字节小端长度><ConformanceRequest>`，回 `<长度><ConformanceResponse>`。

JSPB 回 `skipped`（不在范围内）。
""".

-export([build/2, main/0]).

-define(FILES, [{"conformance/conformance.proto", []},
                {"src/google/protobuf/test_messages_proto2.proto", []},
                {"src/google/protobuf/test_messages_proto3.proto", []},
                {"editions/golden/test_messages_proto2_editions.proto", []},
                {"editions/golden/test_messages_proto3_editions.proto", []},
                {"conformance/test_protos/test_messages_edition2023.proto", []},
                {"conformance/test_protos/test_messages_edition_unstable.proto", [experimental_editions]}]).

%%====================================================================
%% 构建
%%====================================================================

-spec build(string(), string()) -> ok.
build(Src, Out) ->
    Dir = filename:dirname(Out),
    Gen = filename:join(Dir, "gen"),
    Ebin = filename:join(Dir, "ebin"),
    ok = filelib:ensure_path(Gen),
    ok = filelib:ensure_path(Ebin),
    Incs = [Src, filename:join(Src, "src")],
    Mods = lists:append(
             [begin
                  Path = filename:join(Src, F),
                  case beamai_protoc:compile_file(Path, [{include_paths, Incs}, {out_erl, Gen} | [{O, true} || O <- Extra]]) of
                      {ok, Outs} ->
                          [begin
                               {ok, M} = compile:file(Erl, [{outdir, Ebin}, return_errors]),
                               M
                           end || #{erl := Erl} <- Outs, Erl =/= none];
                      {error, Errs, _} ->
                          io:format(standard_error, "跳过 ~ts：~ts~n",
                                    [F, [beamai_protoc:format_error(E) || E <- Errs]]),
                          []
                  end
              end || {F, Extra} <- ?FILES, filelib:is_regular(filename:join(Src, F))]),
    ok = file:write_file(filename:join(Dir, "modules"), io_lib:format("~p.~n", [Mods])),
    Paths = [filename:absname(Ebin) | [P || P <- code:get_path(), string:find(P, "_build/test") =/= nomatch]],
    Script = ["#!/bin/sh\nexec erl -noshell -noinput +A0",
              [[" -pa ", P] || P <- Paths],
              " -env BEAMAI_CONFORMANCE_MODULES ", filename:absname(filename:join(Dir, "modules")),
              " -run beamai_conformance main\n"],
    ok = file:write_file(Out, Script),
    ok = file:change_mode(Out, 8#755).

%%====================================================================
%% 运行
%%====================================================================

-spec main() -> no_return().
main() ->
    {ok, [Mods]} = file:consult(os:getenv("BEAMAI_CONFORMANCE_MODULES")),
    [ok = bpb_registry:register(M) || M <- Mods],
    Port = open_port({fd, 0, 1}, [binary, stream, eof]),
    loop(Port, <<>>).

loop(Port, <<Len:32/little, Req:Len/binary, Rest/binary>>) ->
    Resp = iolist_to_binary(conformance_pb:encode_msg(#{result => handle(Req)},
                                                      'conformance.ConformanceResponse')),
    port_command(Port, [<<(byte_size(Resp)):32/little>>, Resp]),
    loop(Port, Rest);
loop(Port, Buf) ->
    receive
        {Port, {data, D}} -> loop(Port, <<Buf/binary, D/binary>>);
        {Port, eof} -> erlang:halt(0)
    end.

handle(Bin) ->
    Req = conformance_pb:decode_msg(Bin, 'conformance.ConformanceRequest'),
    try run(Req)
    catch
        throw:{skip, Why} -> {skipped, Why};
        C:E:St -> {runtime_error, unicode:characters_to_binary(io_lib:format("~tp:~0tp ~0tp", [C, E, St]))}
    end.

run(#{message_type := TypeName, requested_output_format := Fmt} = Req) ->
    Type = try binary_to_existing_atom(TypeName) catch error:badarg -> throw({skip, <<"unknown type">>}) end,
    Mod = case bpb_registry:lookup(Type) of
              {ok, M} -> M;
              error -> throw({skip, <<"unknown type">>})
          end,
    lists:member(Fmt, ['PROTOBUF', 'JSON', 'TEXT_FORMAT']) orelse throw({skip, <<"output format">>}),
    case parse(Mod, Type, Req) of
        {error, Why} -> {parse_error, Why};
        {ok, Msg} -> serialize(Mod, Type, Msg, Fmt, maps:get(print_unknown_fields, Req, false))
    end.

parse(Mod, Type, #{payload := {protobuf_payload, B}}) ->
    try {ok, Mod:decode_msg(B, Type)}
    catch error:{protobuf_decode, R, C} -> {error, reason(R, C)}
    end;
parse(Mod, Type, #{payload := {json_payload, J}} = Req) ->
    Opts = case maps:get(test_category, Req, undefined) of
               'JSON_IGNORE_UNKNOWN_PARSING_TEST' -> [ignore_unknown];
               _ -> []
           end,
    try {ok, Mod:from_json(bpb_json:decode(J), Type, Opts)}
    catch error:{protobuf_json, R, C} -> {error, reason(R, C)}
    end;
parse(Mod, Type, #{payload := {text_payload, T}}) ->
    try {ok, Mod:from_text(T, Type)}
    catch error:{protobuf_text, R, C} -> {error, reason(R, C)}
    end;
parse(_Mod, _Type, _Req) ->
    throw({skip, <<"input format">>}).

serialize(Mod, Type, Msg, 'PROTOBUF', _PU) ->
    try {protobuf_payload, iolist_to_binary(Mod:encode_msg(Msg, Type))}
    catch error:{protobuf_encode, R, C} -> {serialize_error, reason(R, C)}
    end;
serialize(Mod, Type, Msg, 'JSON', _PU) ->
    try {json_payload, iolist_to_binary(bpb_json:encode(Mod:to_json(Msg, Type)))}
    catch error:{protobuf_json, R, C} -> {serialize_error, reason(R, C)}
    end;
serialize(Mod, Type, Msg, 'TEXT_FORMAT', PU) ->
    try {text_payload, iolist_to_binary(Mod:to_text(Msg, Type, [{print_unknown, PU}]))}
    catch error:{protobuf_text, R, C} -> {serialize_error, reason(R, C)}
    end.

reason(R, C) -> unicode:characters_to_binary(io_lib:format("~0tp ~0tp", [R, C])).
