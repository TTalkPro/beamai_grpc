-module(bpc_scan).
-moduledoc """
.proto 词法分析。

行为对照 protoc 的 `io/tokenizer.cc`（而不只是文档里的 EBNF）：
- 标识符可以以 `_` 开头；
- `-` / `+` 是单独的符号，符号与数值的结合由语法器完成；
- `inf`、`nan`、`true`、`false` 都是普通标识符，含义由上下文决定；
- 字符串字面量的值是**字节**：`\\xHH`、八进制转义直接产出字节，
  `\\u` / `\\U` 产出码点的 UTF-8 编码；相邻字符串的拼接由语法器完成；
- 数字后面紧跟字母（如 `123abc`）报错。

token：

| token | 说明 |
|---|---|
| `{ident, Pos, Bin}` | 标识符（含关键字） |
| `{int, Pos, Int}` | 整数字面量（十进制、八进制、十六进制），值不限范围 |
| `{float, Pos, Float \\| infinity}` | 浮点字面量；超出 double 范围时为 `infinity` |
| `{string, Pos, Bin}` | 单个字符串字面量（转义已展开） |
| `{sym, Pos, Char}` | 单字符符号 |
| `{eof, Pos}` | 结束 |

注释不进 token 流，单独返回：`{comment, Pos, line | block, Text}`。
""".

-export([string/2]).

-export_type([token/0, comment/0]).

-type pos() :: bpc_diag:pos().
-type token() :: {ident, pos(), binary()}
               | {int, pos(), non_neg_integer()}
               | {float, pos(), float() | infinity}
               | {string, pos(), binary()}
               | {sym, pos(), char()}
               | {eof, pos()}.
-type comment() :: {comment, pos(), line | block, binary()}.

-record(st, {file :: binary(),
             line = 1 :: pos_integer(),
             col = 1 :: pos_integer(),
             toks = [] :: [token()],
             comments = [] :: [comment()],
             errs = [] :: [bpc_diag:diag()]}).

-define(is_digit(C), (C >= $0 andalso C =< $9)).
-define(is_letter(C), ((C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse C =:= $_)).
-define(is_ident(C), (?is_letter(C) orelse ?is_digit(C))).
-define(is_hex(C), (?is_digit(C) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F))).
-define(is_oct(C), (C >= $0 andalso C =< $7)).

-doc """
对整个文件做词法分析。返回 `{Tokens, Comments, Diags}`；Tokens 以 `eof` 结尾。
出错时跳过出错的字符继续扫描，尽量收集全部错误。
""".
-spec string(binary(), binary()) -> {[token()], [comment()], [bpc_diag:diag()]}.
string(Bin0, File) ->
    Bin = case Bin0 of
              <<16#EF, 16#BB, 16#BF, Rest/binary>> -> Rest;   % UTF-8 BOM
              _ -> Bin0
          end,
    S = scan(Bin, #st{file = File}),
    {lists:reverse([{eof, {S#st.line, S#st.col}} | S#st.toks]),
     lists:reverse(S#st.comments),
     lists:reverse(S#st.errs)}.

%%--------------------------------------------------------------------

scan(<<>>, S) ->
    S;
scan(<<$\n, R/binary>>, S) ->
    scan(R, S#st{line = S#st.line + 1, col = 1});
scan(<<C, R/binary>>, S) when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\v; C =:= $\f ->
    scan(R, adv(S, 1));
scan(<<"//", R/binary>>, S) ->
    {Text, R2} = take_line(R, <<>>),
    S2 = add_comment(S, line, Text),
    scan(R2, adv(S2, 2 + byte_size(Text)));
scan(<<"/*", R/binary>>, S) ->
    block_comment(R, S, pos(S), adv(S, 2), <<>>);
scan(<<C, _/binary>> = Bin, S) when ?is_letter(C) ->
    {Id, R} = take_while(Bin, fun(X) -> ?is_ident(X) end),
    scan(R, adv(push({ident, pos(S), Id}, S), byte_size(Id)));
scan(<<C, _/binary>> = Bin, S) when ?is_digit(C) ->
    number(Bin, S);
scan(<<$., C, _/binary>> = Bin, S) when ?is_digit(C) ->
    number(Bin, S);
scan(<<Q, R/binary>>, S) when Q =:= $"; Q =:= $' ->
    string_lit(R, Q, pos(S), adv(S, 1), <<>>);
scan(<<C, R/binary>>, S) when C >= 33, C =< 126 ->
    scan(R, adv(push({sym, pos(S), C}, S), 1));
scan(<<C, R/binary>>, S) ->
    Msg = io_lib:format("Invalid character in input: 0x~2.16.0B", [C]),
    scan(R, adv(err(S, pos(S), Msg), 1)).

%%--------------------------------------------------------------------
%% 注释

take_line(<<$\n, _/binary>> = R, Acc) -> {Acc, R};
take_line(<<>>, Acc) -> {Acc, <<>>};
take_line(<<C, R/binary>>, Acc) -> take_line(R, <<Acc/binary, C>>).

block_comment(<<"*/", R/binary>>, S0, Start, S, Acc) ->
    S2 = S#st{comments = [{comment, Start, block, Acc} | S0#st.comments]},
    scan(R, adv(S2, 2));
block_comment(<<$\n, R/binary>>, S0, Start, S, Acc) ->
    block_comment(R, S0, Start, S#st{line = S#st.line + 1, col = 1}, <<Acc/binary, $\n>>);
block_comment(<<C, R/binary>>, S0, Start, S, Acc) ->
    block_comment(R, S0, Start, adv(S, 1), <<Acc/binary, C>>);
block_comment(<<>>, _S0, Start, S, _Acc) ->
    err(S, Start, "End-of-file inside block comment.").

add_comment(S, Kind, Text) ->
    S#st{comments = [{comment, pos(S), Kind, Text} | S#st.comments]}.

%%--------------------------------------------------------------------
%% 数值

number(Bin, S) ->
    Pos = pos(S),
    {Tok, Len, R} = number_token(Bin, Pos),
    S2 = adv(S, Len),
    case Tok of
        {error, Msg} ->
            check_trailing(R, err(S2, Pos, Msg));
        _ ->
            check_trailing(R, push(Tok, S2))
    end.

%% 数字后紧跟字母或数字：报错并吞掉这段，避免连锁错误。
check_trailing(<<C, _/binary>> = R, S) when ?is_letter(C); ?is_digit(C); C =:= $. ->
    {Junk, R2} = take_while(R, fun(X) -> ?is_ident(X) orelse X =:= $. end),
    scan(R2, adv(err(S, pos(S), "Need space between number and identifier."),
                 byte_size(Junk)));
check_trailing(R, S) ->
    scan(R, S).

number_token(<<$0, X, R/binary>>, Pos) when X =:= $x; X =:= $X ->
    {Hex, R2} = take_while(R, fun(C) -> ?is_hex(C) end),
    case Hex of
        <<>> -> {{error, "\"0x\" must be followed by hex digits."}, 2, R2};
        _ -> {{int, Pos, binary_to_integer(Hex, 16)}, 2 + byte_size(Hex), R2}
    end;
number_token(Bin, Pos) ->
    {IntPart, R1} = take_while(Bin, fun(C) -> ?is_digit(C) end),
    {Frac, R2} = case R1 of
                     <<$., R1a/binary>> ->
                         {F, R1b} = take_while(R1a, fun(C) -> ?is_digit(C) end),
                         {{frac, F}, R1b};
                     _ -> {none, R1}
                 end,
    {Exp, R3, ExpErr} = exponent(R2),
    Len = byte_size(Bin) - byte_size(R3),
    case {Frac, Exp} of
        _ when ExpErr ->
            {{error, "\"e\" must be followed by exponent."}, Len, R3};
        {none, none} ->
            int_token(IntPart, Pos, Len, R3);
        _ ->
            {{float, Pos, make_float(IntPart, Frac, Exp)}, Len, R3}
    end.

int_token(<<$0, Oct/binary>>, Pos, Len, R) when Oct =/= <<>> ->
    case lists:all(fun(C) -> ?is_oct(C) end, binary_to_list(Oct)) of
        true -> {{int, Pos, binary_to_integer(Oct, 8)}, Len, R};
        false -> {{error, "Numbers starting with leading zero must be in octal."}, Len, R}
    end;
int_token(Dec, Pos, Len, R) ->
    {{int, Pos, binary_to_integer(Dec)}, Len, R}.

exponent(<<E, R/binary>>) when E =:= $e; E =:= $E ->
    {Sign, R1} = case R of
                     <<$-, Ra/binary>> -> {<<"-">>, Ra};
                     <<$+, Ra/binary>> -> {<<>>, Ra};
                     _ -> {<<>>, R}
                 end,
    case take_while(R1, fun(C) -> ?is_digit(C) end) of
        {<<>>, _} -> {none, R1, true};
        {Digits, R2} -> {<<Sign/binary, Digits/binary>>, R2, false}
    end;
exponent(R) ->
    {none, R, false}.

make_float(IntPart, Frac, Exp) ->
    I = case IntPart of <<>> -> <<"0">>; _ -> IntPart end,
    F = case Frac of {frac, <<>>} -> <<"0">>; {frac, X} -> X; none -> <<"0">> end,
    E = case Exp of none -> <<"0">>; _ -> Exp end,
    Text = <<I/binary, $., F/binary, $e, E/binary>>,
    try binary_to_float(Text)
    catch error:badarg ->
        %% 指数过大溢出成 inf；过小下溢成 0.0
        case binary_to_integer(E) > 0 of
            true -> infinity;
            false -> 0.0
        end
    end.

%%--------------------------------------------------------------------
%% 字符串

string_lit(<<Q, R/binary>>, Q, Start, S, Acc) ->
    scan(R, adv(push({string, Start, Acc}, S), 1));
string_lit(<<$\n, _/binary>> = R, _Q, Start, S, _Acc) ->
    scan(R, err(S, Start, "String literals cannot cross line boundaries."));
string_lit(<<>>, _Q, Start, S, _Acc) ->
    err(S, Start, "Unexpected end of string.");
string_lit(<<$\\, R/binary>>, Q, Start, S, Acc) ->
    case escape(R) of
        {ok, Bytes, Used, R2} ->
            string_lit(R2, Q, Start, adv(S, 1 + Used), <<Acc/binary, Bytes/binary>>);
        {error, Msg, Used, R2} ->
            string_lit(R2, Q, Start, adv(err(S, pos(S), Msg), 1 + Used), Acc)
    end;
string_lit(<<0, R/binary>>, Q, Start, S, Acc) ->
    string_lit(R, Q, Start, adv(err(S, pos(S), "Invalid NUL in string literal."), 1), Acc);
string_lit(<<C, R/binary>>, Q, Start, S, Acc) ->
    string_lit(R, Q, Start, adv(S, 1), <<Acc/binary, C>>).

escape(<<C, R/binary>>) when C =:= $a -> {ok, <<7>>, 1, R};
escape(<<$b, R/binary>>) -> {ok, <<8>>, 1, R};
escape(<<$f, R/binary>>) -> {ok, <<12>>, 1, R};
escape(<<$n, R/binary>>) -> {ok, <<10>>, 1, R};
escape(<<$r, R/binary>>) -> {ok, <<13>>, 1, R};
escape(<<$t, R/binary>>) -> {ok, <<9>>, 1, R};
escape(<<$v, R/binary>>) -> {ok, <<11>>, 1, R};
escape(<<C, R/binary>>) when C =:= $\\; C =:= $'; C =:= $"; C =:= $? -> {ok, <<C>>, 1, R};
escape(<<X, R/binary>>) when X =:= $x; X =:= $X ->
    case R of
        <<A, B, R2/binary>> when ?is_hex(A), ?is_hex(B) ->
            {ok, <<(binary_to_integer(<<A, B>>, 16))>>, 3, R2};
        <<A, R2/binary>> when ?is_hex(A) ->
            {ok, <<(binary_to_integer(<<A>>, 16))>>, 2, R2};
        _ -> {error, "Expected hex digits for escape sequence.", 1, R}
    end;
escape(<<A, R/binary>>) when ?is_oct(A) ->
    {Digits, R2} = take_oct(R, [A], 2),
    V = list_to_integer(Digits, 8),
    {ok, <<(V band 255)>>, length(Digits), R2};
escape(<<$u, R/binary>>) ->
    unicode_escape(R, 4);
escape(<<$U, R/binary>>) ->
    unicode_escape(R, 8);
escape(<<_C, R/binary>>) ->
    {error, "Invalid escape sequence in string literal.", 1, R};
escape(<<>>) ->
    {error, "Unexpected end of string.", 0, <<>>}.

take_oct(<<C, R/binary>>, Acc, N) when N > 0, ?is_oct(C) -> take_oct(R, Acc ++ [C], N - 1);
take_oct(R, Acc, _N) -> {Acc, R}.

unicode_escape(R, N) ->
    case R of
        <<Hex:N/binary, R2/binary>> ->
            case lists:all(fun(C) -> ?is_hex(C) end, binary_to_list(Hex)) of
                true ->
                    CP = binary_to_integer(Hex, 16),
                    try {ok, <<CP/utf8>>, 1 + N, R2}
                    catch error:badarg ->
                        {error, "Invalid unicode code point in escape sequence.", 1 + N, R2}
                    end;
                false ->
                    {error, "Expected hex digits for escape sequence.", 1, R}
            end;
        _ ->
            {error, "Expected hex digits for escape sequence.", 1, R}
    end.

%%--------------------------------------------------------------------
%% 工具

take_while(Bin, Pred) -> take_while(Bin, Pred, 0).

take_while(Bin, Pred, N) ->
    case Bin of
        <<_:N/binary, C, _/binary>> ->
            case Pred(C) of
                true -> take_while(Bin, Pred, N + 1);
                false -> split_at(Bin, N)
            end;
        _ -> split_at(Bin, N)
    end.

split_at(Bin, N) ->
    <<H:N/binary, T/binary>> = Bin,
    {H, T}.

pos(#st{line = L, col = C}) -> {L, C}.

adv(S, N) -> S#st{col = S#st.col + N}.

push(Tok, S) -> S#st{toks = [Tok | S#st.toks]}.

err(S, Pos, Msg) -> S#st{errs = [bpc_diag:error(S#st.file, Pos, Msg) | S#st.errs]}.
