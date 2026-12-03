-module(bgc_test_http).
-moduledoc "测试用的非 gRPC HTTP 处理器：按初始状态回固定的 HTTP 状态码和 HTML（`bgc_SUITE:http_status`）。".
-behaviour(cowboy_handler).
-export([init/2]).

init(Req0, Status) ->
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<"text/html">>}, <<"<html>nope</html>">>, Req0), Status}.
