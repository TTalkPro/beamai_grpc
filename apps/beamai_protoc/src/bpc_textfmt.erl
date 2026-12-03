-module(bpc_textfmt).
-moduledoc """
text format 子集：只服务 .proto 里选项的聚合值（`option (x) = { ... };`）。

直接吃 `bpc_scan` 的 token（.proto 里的 `//` 注释已经被词法剥掉）。
语法照 reference/protobuf/textformat-spec.md：

```
Message    = { Field [ "," | ";" ] }
Field      = FieldName ":" ( ScalarValue | MessageValue | "[" [ Value { "," Value } ] "]" )
           | FieldName [ ":" ] ( MessageValue | "[" [ MessageValue { "," MessageValue } ] "]" )
FieldName  = ident | "[" TypeName "]" | "[" Domain "/" TypeName "]"
MessageValue = "{" Message "}" | "<" Message ">"
```

结果：

```erlang
message() :: [#{name := field_name(), value := value(), pos := pos()}]
field_name() :: {field, binary()} | {ext, binary()} | {any, Domain :: binary(), TypeName :: binary()}
value()   :: {ident, binary()} | {neg_ident, binary()} | {int, integer()}
           | {float, float() | infinity | '-infinity'} | {string, binary()}
           | {message, message()} | {list, [value()]}
```
""".

-export([message/2]).

-export_type([message/0, value/0, field_name/0]).

-type pos() :: bpc_diag:pos().
-type field_name() :: {field, binary()} | {ext, binary()} | {any, binary(), binary()}.
-type value() :: {ident, binary()} | {neg_ident, binary()} | {int, integer()}
               | {float, float() | infinity | '-infinity'} | {string, binary()}
               | {message, message()} | {list, [value()]}.
-type message() :: [#{name := field_name(), value := value(), pos := pos()}].

-doc """
解析消息体，直到遇到结束符 `Close`（`$}` 或 `$>`）。`Toks` 从左括号之后开始；
返回 `{Fields, Rest}`，Rest 从结束符之后开始。出错抛 `{perr, Pos, Msg}`
（与 `bpc_parse` 相同，由调用方做错误恢复）。
""".
-spec message([bpc_scan:token()], $} | $>) -> {message(), [bpc_scan:token()]}.
message(Toks, Close) ->
    fields(Toks, Close, []).

fields([{sym, _, Close} | Rest], Close, Acc) ->
    {lists:reverse(Acc), Rest};
fields([{eof, Pos} | _], _Close, _Acc) ->
    fail(Pos, "Unexpected end of input in aggregate value.");
fields(Toks, Close, Acc) ->
    {Field, Rest} = field(Toks),
    Rest2 = case Rest of
                [{sym, _, Sep} | R] when Sep =:= $,; Sep =:= $; -> R;
                _ -> Rest
            end,
    fields(Rest2, Close, [Field | Acc]).

field(Toks0) ->
    Pos = tok_pos(hd(Toks0)),
    {Name, Toks1} = field_name(Toks0),
    {Value, Toks2} =
        case Toks1 of
            [{sym, _, $:} | R] -> value_after_colon(R);
            [{sym, _, Open} | _] when Open =:= ${; Open =:= $<; Open =:= $[ ->
                message_or_list(Toks1);
            [T | _] -> fail(tok_pos(T), "Expected \":\" or \"{\".")
        end,
    {#{name => Name, value => Value, pos => Pos}, Toks2}.

field_name([{ident, _, Id} | R]) ->
    {{field, Id}, R};
field_name([{sym, _, $[} | R0]) ->
    {First, R1} = dotted(R0),
    case R1 of
        [{sym, _, $/} | R2] ->
            {TypeName, R3} = type_url_rest(R2),
            {{any, First, TypeName}, expect(R3, $])};
        _ ->
            {{ext, First}, expect(R1, $])}
    end;
field_name([T | _]) ->
    fail(tok_pos(T), "Expected field name.").

%% Any 的 type URL 里类型名之前还可以有若干段 "/"。
type_url_rest(Toks) ->
    {Seg, R} = dotted(Toks),
    case R of
        [{sym, _, $/} | R2] ->
            {More, R3} = type_url_rest(R2),
            {<<Seg/binary, $/, More/binary>>, R3};
        _ ->
            {Seg, R}
    end.

dotted([{sym, _, $.} | R]) ->
    {Name, R2} = dotted(R),
    {<<$., Name/binary>>, R2};
dotted([{ident, _, Id} | R]) ->
    dotted_rest(R, Id);
dotted([T | _]) ->
    fail(tok_pos(T), "Expected identifier.").

dotted_rest([{sym, _, $.}, {ident, _, Id} | R], Acc) ->
    dotted_rest(R, <<Acc/binary, $., Id/binary>>);
dotted_rest(R, Acc) ->
    {Acc, R}.

value_after_colon([{sym, _, $[} | R]) ->
    list(R, []);
value_after_colon([{sym, _, Open} | _] = Toks) when Open =:= ${; Open =:= $< ->
    message_value(Toks);
value_after_colon(Toks) ->
    scalar(Toks).

message_or_list([{sym, _, $[} | R]) ->
    list(R, []);
message_or_list(Toks) ->
    message_value(Toks).

message_value([{sym, _, ${} | R]) ->
    {Fields, R2} = message(R, $}),
    {{message, Fields}, R2};
message_value([{sym, _, $<} | R]) ->
    {Fields, R2} = message(R, $>),
    {{message, Fields}, R2}.

list([{sym, _, $]} | R], Acc) ->
    {{list, lists:reverse(Acc)}, R};
list(Toks, Acc) ->
    {V, R} = case Toks of
                 [{sym, _, Open} | _] when Open =:= ${; Open =:= $< -> message_value(Toks);
                 _ -> scalar(Toks)
             end,
    case R of
        [{sym, _, $,} | R2] -> list(R2, [V | Acc]);
        [{sym, _, $]} | R2] -> {{list, lists:reverse([V | Acc])}, R2};
        [T | _] -> fail(tok_pos(T), "Expected \",\" or \"]\".")
    end.

scalar([{sym, _, $-} | R]) ->
    case R of
        [{int, _, I} | R2] -> {{int, -I}, R2};
        [{float, _, infinity} | R2] -> {{float, '-infinity'}, R2};
        [{float, _, F} | R2] -> {{float, -F}, R2};
        [{ident, _, Id} | R2] -> {{neg_ident, Id}, R2};
        [T | _] -> fail(tok_pos(T), "Expected number.")
    end;
scalar([{int, _, I} | R]) -> {{int, I}, R};
scalar([{float, _, F} | R]) -> {{float, F}, R};
scalar([{ident, _, Id} | R]) -> {{ident, Id}, R};
scalar([{string, _, S} | R]) -> strings(R, S);
scalar([T | _]) -> fail(tok_pos(T), "Expected value.").

strings([{string, _, More} | R], Acc) -> strings(R, <<Acc/binary, More/binary>>);
strings(R, Acc) -> {{string, Acc}, R}.

expect([{sym, _, C} | R], C) -> R;
expect([T | _], C) -> fail(tok_pos(T), io_lib:format("Expected \"~c\".", [C])).

tok_pos({eof, Pos}) -> Pos;
tok_pos(T) -> element(2, T).

fail(Pos, Msg) -> throw({perr, Pos, Msg}).
