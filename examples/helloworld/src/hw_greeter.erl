-module(hw_greeter).
-moduledoc "示例：实现生成的服务端 behaviour（gRPC 服务端在 M8 落地后即可挂上）。".
-behaviour(helloworld_greeter_bhvr).

-export([say_hello/2, say_hello_stream/2, collect/1, chat/1]).

say_hello(#{name := Name}, Ctx) ->
    {ok, #{message => <<"Hello, ", Name/binary>>}, Ctx}.

say_hello_stream(_Req, _Stream) ->
    ok.

collect(Stream) ->
    {ok, #{message => <<"collected">>}, Stream}.

chat(_Stream) ->
    ok.
