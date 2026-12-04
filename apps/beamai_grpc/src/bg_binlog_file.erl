-module(bg_binlog_file).
-moduledoc """
binary logging 的文件 sink（designs/binlog.md §1）：每条 `GrpcLogEntry` 前面加 4 字节大端长度追加到文件，
格式与 grpc-go 的 `NewTempFileSink` 相同。放进用户的监督树：

```erlang
Children = [bg_binlog_file:child_spec(my_binlog, "/var/log/grpc.binlog")],
...
beamai_grpc_server:start(api, #{..., binary_log => #{filter => "*", sink => {bg_binlog_file, my_binlog}}}).
```

`write/2` 是 cast（不阻塞调用）；`sync/1` 等之前的写入都落盘（测试用）。
""".
-behaviour(gen_server).

-export([start_link/2, child_spec/2, write/2, sync/1, read/1]).
-export([init/1, handle_call/3, handle_cast/2, terminate/2]).

-doc "启动并以 `Name` 在本地注册。".
-spec start_link(atom(), file:filename_all()) -> {ok, pid()} | {error, term()}.
start_link(Name, Path) ->
    gen_server:start_link({local, Name}, ?MODULE, Path, []).

-spec child_spec(atom(), file:filename_all()) -> supervisor:child_spec().
child_spec(Name, Path) ->
    #{id => {?MODULE, Name}, start => {?MODULE, start_link, [Name, Path]}}.

-doc "sink 回调：追加一条（异步）。".
-spec write(atom() | pid(), binary()) -> ok.
write(Name, Entry) ->
    gen_server:cast(Name, {write, Entry}).

-doc "等之前的写入完成并刷到磁盘。".
-spec sync(atom() | pid()) -> ok.
sync(Name) ->
    gen_server:call(Name, sync).

-doc "读回一个 binlog 文件：每条是编码好的 `GrpcLogEntry`。".
-spec read(file:filename_all()) -> {ok, [binary()]} | {error, term()}.
read(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> split(Bin, []);
        {error, _} = E -> E
    end.

split(<<>>, Acc) -> {ok, lists:reverse(Acc)};
split(<<Len:32/big, E:Len/binary, Rest/binary>>, Acc) -> split(Rest, [E | Acc]);
split(_, _Acc) -> {error, truncated}.

%%--------------------------------------------------------------------

-doc false.
init(Path) ->
    ok = filelib:ensure_dir(Path),
    case file:open(Path, [append, raw, binary]) of
        {ok, Fd} -> {ok, Fd};
        {error, R} -> {stop, R}
    end.

-doc false.
handle_call(sync, _From, Fd) ->
    {reply, file:datasync(Fd), Fd}.

-doc false.
handle_cast({write, Entry}, Fd) ->
    _ = file:write(Fd, [<<(byte_size(Entry)):32/big>>, Entry]),
    {noreply, Fd}.

-doc false.
terminate(_Reason, Fd) ->
    file:close(Fd).
