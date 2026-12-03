-module(helloworld).
-moduledoc "示例：用生成的 helloworld_pb 编解码，转 JSON。".

-export([demo/0]).

-spec demo() -> #{binary := binary(), json := binary(), decoded := map()}.
demo() ->
    Req = #{name => <<"world">>, mood => 'HAPPY'},
    Bin = iolist_to_binary(helloworld_pb:encode_msg(Req, 'helloworld.HelloRequest')),
    Decoded = helloworld_pb:decode_msg(Bin, 'helloworld.HelloRequest'),
    {ok, Json} = beamai_protobuf:to_json(Decoded, 'helloworld.HelloRequest'),
    #{binary => Bin, json => Json, decoded => Decoded}.
