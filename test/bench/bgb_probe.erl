-module(bgb_probe).
-moduledoc """
基准用（M11-05）：在服务端节点上按进程类别统计 reductions，看连接进程（拆帧、组帧、HTTP/2）与
handler 进程（解码、用户逻辑、编码）各占多少。由探测节点 `rpc:call(Node, bgb_probe, snapshot, [])`。

handler 每个 RPC 一个、做完就退出，两次快照都看不到它：用全节点的 `exact_reductions` 增量减去
活着的进程的增量，余下的算作"短命进程"（几乎都是 handler）。
""".

-export([snapshot/0, diff/2, eprof_conn/2]).

-spec snapshot() -> map().
snapshot() ->
    {Total, _} = erlang:statistics(exact_reductions),
    (snapshot1())#{total => Total}.

snapshot1() ->
    lists:foldl(fun(P, Acc) ->
                        case erlang:process_info(P, [reductions, dictionary, initial_call]) of
                            undefined -> Acc;
                            Info ->
                                K = kind(Info),
                                {reductions, R} = lists:keyfind(reductions, 1, Info),
                                Acc#{K => maps:get(K, Acc, 0) + R,
                                     procs => (maps:get(procs, Acc))#{P => {K, R}}}
                        end
                end, #{conn => 0, handler => 0, other => 0, procs => #{}}, erlang:processes()).

%% 两次快照之间：conn = 连接进程，other = 其余活着的进程，short = 短命进程（handler）
-spec diff(map(), map()) -> #{conn | other | short => non_neg_integer()}.
diff(#{procs := Before, total := T0}, #{procs := After, total := T1}) ->
    Alive = maps:fold(fun(P, {K, R}, Acc) ->
                              R0 = case maps:find(P, Before) of {ok, {_, X}} -> X; error -> 0 end,
                              K1 = case K of handler -> short; _ -> K end,
                              Acc#{K1 => maps:get(K1, Acc, 0) + (R - R0)}
                      end, #{conn => 0, other => 0, short => 0}, After),
    #{conn := C, other := O} = Alive,
    Alive#{short => max(0, (T1 - T0) - C - O)}.

kind(Info) ->
    {dictionary, D} = lists:keyfind(dictionary, 1, Info),
    case proplists:get_value('$initial_call', D) of
        {cowboy_clear, connection_process, _} -> conn;
        {cowboy_tls, connection_process, _} -> conn;
        {bgs_handler, run, _} -> handler;
        _ -> other
    end.

-doc "对全部连接进程做 Ms 毫秒的 eprof，按时间排序的结果写进 File。".
-spec eprof_conn(pos_integer(), file:filename()) -> ok.
eprof_conn(Ms, File) ->
    Conns = [P || P <- erlang:processes(), {dictionary, D} <- [erlang:process_info(P, dictionary)],
                  kind([{dictionary, D}]) =:= conn],
    _ = eprof:start(),
    profiling = eprof:start_profiling(Conns, {'_', '_', '_'}, [{set_on_spawn, false}]),
    timer:sleep(Ms),
    profiling_stopped = eprof:stop_profiling(),
    ok = eprof:log(File),
    _ = eprof:analyze(total, [{sort, time}]),
    stopped = eprof:stop(),
    ok.
