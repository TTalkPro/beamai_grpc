-module(bgc_resolver_static).
-moduledoc "静态地址：`ipv4:`、`ipv6:`、`unix:`、`unix-abstract:` 和直接给的地址列表（`bgc_resolver`）。".
-behaviour(bgc_resolver).

-export([parse/1, resolve/2, dynamic/0, addresses/1]).

parse("ipv4:" ++ L) -> list(L, fun ipv4/1);
parse("ipv6:" ++ L) -> list(L, fun ipv6/1);
parse("unix-abstract:" ++ Name) -> {ok, [{unix, <<0, (unicode:characters_to_binary(Name))/binary>>}]};
parse("unix://" ++ Path) ->
    case Path of
        "/" ++ _ -> {ok, [{unix, unicode:characters_to_binary(Path)}]};
        _ -> error   %% unix://authority/... 不支持
    end;
parse("unix:" ++ Path) when Path =/= "" -> {ok, [{unix, unicode:characters_to_binary(Path)}]};
parse(_) -> error.

resolve(Addrs, _Opts) -> {ok, Addrs}.

dynamic() -> false.

-doc "校验直接给的 `[{Host, Port}]`。".
-spec addresses([term()]) -> {ok, [bgc_resolver:address()]} | error.
addresses(L) ->
    case lists:all(fun({unix, P}) -> is_binary(P);
                      ({_, Port}) -> is_integer(Port) andalso Port > 0 andalso Port < 65536;
                      (_) -> false
                   end, L) of
        true -> {ok, L};
        false -> error
    end.

list(L, F) ->
    try {ok, [F(string:trim(E)) || E <- string:lexemes(L, ",")]}
    catch _:_ -> error
    end.

ipv4(HP) ->
    [H, P] = string:split(HP, ":", trailing),
    {ok, Ip} = inet:parse_ipv4strict_address(H),
    {Ip, bgc_resolver_dns:port(P)}.

ipv6("[" ++ Rest) ->
    [H, ":" ++ P] = string:split(Rest, "]"),
    {ok, Ip} = inet:parse_ipv6strict_address(H),
    {Ip, bgc_resolver_dns:port(P)};
ipv6(H) ->
    %% 没有端口时只能是裸地址
    {ok, Ip} = inet:parse_ipv6strict_address(H),
    {Ip, 443}.
