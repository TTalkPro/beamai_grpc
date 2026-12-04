-module(bgc_service_config).
-moduledoc """
service config（designs/grpc-client.md §6；service_config.md、gRFC A2 / A6 的子集），JSON 映射：

- `loadBalancingConfig`：`[{"pick_first": {"shuffleAddressList": bool}} | {"round_robin": {}} |
  {"weighted_round_robin": {...}}]`，取第一个认识的；也认旧字段 `loadBalancingPolicy: "round_robin"`。
  `weighted_round_robin`（gRFC A58）的字段：`enableOobLoadReport`、`oobReportingPeriod`、`blackoutPeriod`、
  `weightExpirationPeriod`、`weightUpdatePeriod`（Duration，不小于 100 ms）、`errorUtilizationPenalty`（≥ 0）。
- `methodConfig[]`：`name: [{service, method}]`；只写 service 是服务级缺省，`{}`（或 service 为空）
  是全局缺省；字段 `timeout`（Duration 字符串，如 `"1.5s"`）、`waitForReady`、
  `maxRequestMessageBytes`、`maxResponseMessageBytes`、`retryPolicy`、`hedgingPolicy`。
- `retryPolicy`：`maxAttempts`（≥ 2，超过 5 按 5）、`initialBackoff`、`maxBackoff`、`backoffMultiplier`、
  `retryableStatusCodes`（名字如 `"UNAVAILABLE"` 或数字）。都必填，不合法时整份配置不合法（A6）。
- `hedgingPolicy`：`maxAttempts`（≥ 2，超过 5 按 5，必填）、`hedgingDelay`（可省，缺省 0，
  0 表示立即把所有尝试都发出去）、`nonFatalStatusCodes`（可省，缺省空）。与 `retryPolicy` 互斥
  （同时出现时整份配置不合法，A6 的 oneof）。
- `retryThrottling`：`maxTokens`（1–1000）、`tokenRatio`（> 0，精确到 0.001）。

解析结果：

```erlang
#{lb => undefined | {pick_first, #{shuffle := boolean()}} | {round_robin, #{}} | {weighted_round_robin, map()},
  methods => #{{Service, Method} | {Service, '_'} | '_' => method_config()},
  throttling => undefined | #{max_tokens := pos_integer(), token_ratio_milli := pos_integer()}}
```
""".

-export([parse/1, method_config/3, empty/0, from_txt/2]).

-export_type([t/0, method_config/0, retry_policy/0, hedging_policy/0]).

-type retry_policy() :: #{max_attempts := 2..5, initial_backoff := pos_integer(), max_backoff := pos_integer(),
                          multiplier := float(), codes := [beamai_grpc:status()]}.
-type hedging_policy() :: #{max_attempts := 2..5, delay := non_neg_integer(),
                            codes := [beamai_grpc:status()]}.
-type method_config() :: #{timeout => pos_integer(), wait_for_ready => boolean(), max_request => non_neg_integer(),
                           max_response => non_neg_integer(), retry => retry_policy(),
                           hedge => hedging_policy()}.
-type t() :: #{lb := undefined | {pick_first, #{shuffle := boolean()}} | {round_robin, #{}},
               methods := #{term() => method_config()},
               throttling := undefined | #{max_tokens := pos_integer(), token_ratio_milli := pos_integer()}}.

-spec empty() -> t().
empty() -> #{lb => undefined, methods => #{}, throttling => undefined}.

-doc """
DNS TXT 记录 → 这个客户端的 service config（gRFC A2）。Records 是 `_grpc_config.<host>` 的全部 TXT 记录，
每条是若干字符串（按顺序拼起来）。只看以 `grpc_config=` 开头的那条（有多条时整份不合法），后面是
choice 的 JSON 数组：

```json
[{"clientLanguage": ["erlang"], "percentage": 50, "clientHostname": ["web-1"],
  "serviceConfig": {...}}]
```

取第一个匹配的 choice：`clientLanguage` 缺省或包含 `erlang`（不分大小写），`percentage` 缺省或
随机数（1–100）不大于它，`clientHostname` 缺省或包含 Hostname。choice 只能有这四个字段，
`serviceConfig` 必填；任何一个 choice 不合法，整份不合法。

返回 `{ok, t()}`；`none`：没有 `grpc_config=` 记录，或没有匹配的 choice；`{error, Reason}`：不合法。
""".
-spec from_txt([[string() | binary()]], string() | binary()) -> {ok, t()} | none | {error, term()}.
from_txt(Records, Hostname) ->
    Joined = [iolist_to_binary(R) || R <- Records],
    case [Rest || <<"grpc_config=", Rest/binary>> <- Joined] of
        [] -> none;
        [Json] -> choices(Json, unicode:characters_to_binary(Hostname));
        [_, _ | _] -> {error, multiple_grpc_config_records}
    end.

choices(Json, Host) ->
    try json:decode(Json) of
        Cs when is_list(Cs) ->
            case lists:dropwhile(fun valid_choice/1, Cs) of
                [] -> select(Cs, Host);
                [Bad | _] -> {error, {bad_choice, Bad}}
            end;
        _ -> {error, choices_not_a_list}
    catch
        error:R -> {error, {bad_json, R}}
    end.

valid_choice(#{<<"serviceConfig">> := SC} = C) when is_map(SC) ->
    maps:size(maps:without([<<"clientLanguage">>, <<"percentage">>, <<"clientHostname">>, <<"serviceConfig">>], C)) =:= 0
        andalso strings(maps:get(<<"clientLanguage">>, C, []))
        andalso strings(maps:get(<<"clientHostname">>, C, []))
        andalso case maps:get(<<"percentage">>, C, 100) of
                    P when is_integer(P), P >= 0, P =< 100 -> true;
                    _ -> false
                end;
valid_choice(_) -> false.

strings(L) -> is_list(L) andalso lists:all(fun is_binary/1, L).

select([], _Host) -> none;
select([C | Rest], Host) ->
    Lang = case maps:find(<<"clientLanguage">>, C) of
               error -> true;
               {ok, Ls} -> lists:member(<<"erlang">>, [string:lowercase(L) || L <- Ls])
           end,
    Pct = rand:uniform(100) =< maps:get(<<"percentage">>, C, 100),
    HostOk = case maps:find(<<"clientHostname">>, C) of
                 error -> true;
                 {ok, Hs} -> lists:member(Host, Hs)
             end,
    case Lang andalso Pct andalso HostOk of
        true -> parse(maps:get(<<"serviceConfig">>, C));
        false -> select(Rest, Host)
    end.

-doc "解析 JSON 文本或已解码的 map（键是二进制）。".
-spec parse(binary() | map()) -> {ok, t()} | {error, term()}.
parse(Json) when is_binary(Json) ->
    try json:decode(Json) of
        M when is_map(M) -> parse(M);
        _ -> {error, not_an_object}
    catch
        error:R -> {error, {bad_json, R}}
    end;
parse(M) when is_map(M) ->
    try
        {ok, #{lb => lb(M), methods => methods(maps:get(<<"methodConfig">>, M, [])),
               throttling => throttling(maps:get(<<"retryThrottling">>, M, undefined))}}
    catch
        throw:{bad, R} -> {error, R}
    end.

-doc "某个方法生效的配置：精确匹配 > 服务级 > 全局；都没有时 `#{}`。".
-spec method_config(t(), binary(), binary()) -> method_config().
method_config(#{methods := Ms}, Service, Method) ->
    case Ms of
        #{{Service, Method} := C} -> C;
        #{{Service, '_'} := C} -> C;
        #{'_' := C} -> C;
        _ -> #{}
    end.

%%--------------------------------------------------------------------

bad(R) -> throw({bad, R}).

lb(#{<<"loadBalancingConfig">> := L}) when is_list(L) ->
    first_lb(L);
lb(#{<<"loadBalancingConfig">> := _}) -> bad(bad_load_balancing_config);
lb(#{<<"loadBalancingPolicy">> := P}) ->
    case string:lowercase(P) of
        <<"round_robin">> -> {round_robin, #{}};
        <<"pick_first">> -> {pick_first, #{shuffle => false}};
        _ -> bad({unknown_lb_policy, P})
    end;
lb(_) -> undefined.

first_lb([]) -> bad(no_supported_lb_policy);
first_lb([M | T]) when is_map(M), map_size(M) =:= 1 ->
    case maps:to_list(M) of
        [{<<"pick_first">>, C}] when is_map(C) -> {pick_first, #{shuffle => maps:get(<<"shuffleAddressList">>, C, false) =:= true}};
        [{<<"round_robin">>, C}] when is_map(C) -> {round_robin, #{}};
        [{<<"weighted_round_robin">>, C}] when is_map(C) -> {weighted_round_robin, wrr(C)};
        _ -> first_lb(T)
    end;
first_lb(_) -> bad(bad_load_balancing_config).

%% weighted_round_robin（gRFC A58）：毫秒；周期可以写 0s（blackout 0 表示不等待）
wrr(C) ->
    D = bgc_orca:default_config(),
    Dur = fun(K, Def) -> case maps:get(K, C, undefined) of undefined -> Def; V -> duration0(V) end end,
    Penalty = case maps:get(<<"errorUtilizationPenalty">>, C, 1.0) of
                  P when is_number(P), P >= 0 -> float(P);
                  P -> bad({bad_error_utilization_penalty, P})
              end,
    #{enable_oob_load_report => bool(maps:get(<<"enableOobLoadReport">>, C, false)),
      oob_reporting_period => max(1, Dur(<<"oobReportingPeriod">>, maps:get(oob_reporting_period, D))),
      blackout_period => Dur(<<"blackoutPeriod">>, maps:get(blackout_period, D)),
      weight_expiration_period => max(1, Dur(<<"weightExpirationPeriod">>, maps:get(weight_expiration_period, D))),
      weight_update_period => max(100, Dur(<<"weightUpdatePeriod">>, maps:get(weight_update_period, D))),
      error_utilization_penalty => Penalty}.

methods(L) when is_list(L) ->
    lists:foldl(fun(MC, Acc) ->
                        C = method(MC),
                        Names = names(maps:get(<<"name">>, MC, [])),
                        lists:foldl(fun(N, A) ->
                                            case maps:is_key(N, A) of
                                                true -> bad({duplicate_name, N});
                                                false -> A#{N => C}
                                            end
                                    end, Acc, Names)
                end, #{}, L);
methods(_) -> bad(bad_method_config).

names(L) when is_list(L) -> [name(N) || N <- L];
names(_) -> bad(bad_name).

name(N) when is_map(N) ->
    case {maps:get(<<"service">>, N, <<>>), maps:get(<<"method">>, N, <<>>)} of
        {<<>>, <<>>} -> '_';
        {<<>>, _} -> bad({method_without_service, N});
        {S, <<>>} when is_binary(S) -> {S, '_'};
        {S, M} when is_binary(S), is_binary(M) -> {S, M};
        _ -> bad({bad_name, N})
    end;
name(N) -> bad({bad_name, N}).

method(MC) when is_map(MC) ->
    case {maps:is_key(<<"retryPolicy">>, MC), maps:is_key(<<"hedgingPolicy">>, MC)} of
        {true, true} -> bad({retry_and_hedging, MC});
        _ ->
            Fs = [{timeout, <<"timeout">>, fun duration/1},
                  {wait_for_ready, <<"waitForReady">>, fun bool/1},
                  {max_request, <<"maxRequestMessageBytes">>, fun non_neg/1},
                  {max_response, <<"maxResponseMessageBytes">>, fun non_neg/1},
                  {retry, <<"retryPolicy">>, fun retry/1},
                  {hedge, <<"hedgingPolicy">>, fun hedge/1}],
            maps:from_list([{K, F(V)} || {K, J, F} <- Fs,
                                    (V = maps:get(J, MC, undefined)) =/= undefined])
    end;
method(_) -> bad(bad_method_config).

retry(R) when is_map(R) ->
    Get = fun(K) ->
                  case maps:get(K, R, undefined) of
                      undefined -> bad({retry_policy_missing, K});
                      V -> V
                  end
          end,
    Max = case Get(<<"maxAttempts">>) of
              N when is_integer(N), N >= 2 -> min(N, 5);
              N -> bad({bad_max_attempts, N})
          end,
    Mult = case Get(<<"backoffMultiplier">>) of
               X when is_number(X), X > 0 -> float(X);
               X -> bad({bad_backoff_multiplier, X})
           end,
    Codes = case Get(<<"retryableStatusCodes">>) of
                [_ | _] = Cs -> [code(C) || C <- Cs];
                Cs -> bad({bad_retryable_status_codes, Cs})
            end,
    #{max_attempts => Max, initial_backoff => duration(Get(<<"initialBackoff">>)),
      max_backoff => duration(Get(<<"maxBackoff">>)), multiplier => Mult, codes => Codes};
retry(R) -> bad({bad_retry_policy, R}).

%% hedgingPolicy（A6）：maxAttempts 必填；hedgingDelay 可省（缺省 0：立即全发）；
%% nonFatalStatusCodes 可省或为空表（缺省空：任何失败都是致命的）
hedge(H) when is_map(H) ->
    Max = case maps:get(<<"maxAttempts">>, H, undefined) of
              N when is_integer(N), N >= 2 -> min(N, 5);
              N -> bad({bad_max_attempts, N})
          end,
    Delay = case maps:get(<<"hedgingDelay">>, H, undefined) of
                undefined -> 0;
                D -> duration0(D)
            end,
    Codes = case maps:get(<<"nonFatalStatusCodes">>, H, undefined) of
                undefined -> [];
                Cs when is_list(Cs) -> [code(C) || C <- Cs];
                Cs -> bad({bad_non_fatal_status_codes, Cs})
            end,
    #{max_attempts => Max, delay => Delay, codes => Codes};
hedge(H) -> bad({bad_hedging_policy, H}).

code(N) when is_integer(N), N >= 0, N =< 16 -> bg_status:from_int(N);
code(B) when is_binary(B) ->
    case [S || S <- bg_status:all(), bg_status:name(S) =:= string:uppercase(B)] of
        [S] -> S;
        [] -> bad({bad_status_code, B})
    end;
code(C) -> bad({bad_status_code, C}).

throttling(undefined) -> undefined;
throttling(#{<<"maxTokens">> := Max, <<"tokenRatio">> := Ratio})
  when is_integer(Max), Max >= 1, Max =< 1000, is_number(Ratio), Ratio > 0 ->
    #{max_tokens => Max, token_ratio_milli => max(1, trunc(Ratio * 1000))};
throttling(T) -> bad({bad_retry_throttling, T}).

%% Duration 的 JSON 写法："1.5s"，最多 9 位小数；转成毫秒（向上取整，至少 1）
duration(B) when is_binary(B) ->
    case re:run(B, <<"^([0-9]+)(?:\\.([0-9]{1,9}))?s$">>, [{capture, all_but_first, binary}]) of
        {match, [S]} -> positive(binary_to_integer(S) * 1000000000);
        {match, [S, F]} ->
            Frac = binary_to_integer(F) * pow10(9 - byte_size(F)),
            positive(binary_to_integer(S) * 1000000000 + Frac);
        nomatch -> bad({bad_duration, B})
    end;
duration(D) -> bad({bad_duration, D}).

%% hedgingDelay 允许 0
duration0(B) when is_binary(B) ->
    case re:run(B, <<"^([0-9]+)(?:\\.([0-9]{1,9}))?s$">>, [{capture, all_but_first, binary}]) of
        {match, [S]} -> millis(binary_to_integer(S) * 1000000000);
        {match, [S, F]} ->
            Frac = binary_to_integer(F) * pow10(9 - byte_size(F)),
            millis(binary_to_integer(S) * 1000000000 + Frac);
        nomatch -> bad({bad_duration, B})
    end;
duration0(D) -> bad({bad_duration, D}).

positive(0) -> bad(zero_duration);
positive(Ns) -> millis(Ns).

millis(Ns) -> (Ns + 999999) div 1000000.

pow10(0) -> 1;
pow10(N) -> 10 * pow10(N - 1).

bool(B) when is_boolean(B) -> B;
bool(B) -> bad({bad_bool, B}).

non_neg(N) when is_integer(N), N >= 0 -> N;
non_neg(N) -> bad({bad_size, N}).
