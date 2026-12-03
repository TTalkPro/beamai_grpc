-module(rbg_prv).
-moduledoc """
三个 provider 共用的部分：从 rebar3 状态里取出要处理的 app，组装 `rbg_compile:ctx()`。
这里集中了对 rebar3 API 的调用（rebar_state / rebar_app_info / rebar_dir / rebar_api）。
""".

-export([apps/1, ctx/2, info/2, warn/2]).


-doc "作为 compile 的钩子时只处理当前 app；单独运行时处理全部项目 app。".
-spec apps(term()) -> [term()].
apps(State) ->
    case rebar_state:current_app(State) of
        undefined -> rebar_state:project_apps(State);
        App -> [App]
    end.

-doc "一个 app 的 ctx。".
-spec ctx(term(), term()) -> rbg_compile:ctx().
ctx(State, App) ->
    DepDirs = [D || Dep <- rebar_state:all_deps(State),
                    D <- [filename:join(rebar_app_info:dir(Dep), "priv/proto")],
                    filelib:is_dir(D)],
    #{app => binary_to_atom(rebar_app_info:name(App)),
      dir => rebar_app_info:dir(App),
      base_dir => rebar_dir:base_dir(State),
      config => rebar_opts:get(rebar_app_info:opts(App), beamai_protoc, []),
      dep_proto_dirs => DepDirs,
      plugin_vsn => plugin_vsn(),
      log => fun(info, F, A) -> info(F, A); (warn, F, A) -> warn(F, A) end}.

plugin_vsn() ->
    _ = application:load(rebar3_beamai_grpc),
    case application:get_key(rebar3_beamai_grpc, vsn) of
        {ok, V} -> V;
        undefined -> "0"
    end.

-spec info(string(), list()) -> ok.
info(F, A) -> rebar_api:info(F, A).

-spec warn(string(), list()) -> ok.
warn(F, A) -> rebar_api:warn(F, A).
