-module(bpc_diag).
-moduledoc """
编译诊断（错误 / 警告）。

统一形状：`#{severity, file, pos, message}`，`pos` 为 `{Line, Col}`（都从 1 起，列按字节计）。
对外输出格式与 protoc 相同：`file:line:col: error: message`。
""".

-export([error/3, warning/3, format/1, format_all/1, errors/1, warnings/1]).

-export_type([diag/0, pos/0, severity/0]).

-type pos() :: {pos_integer(), pos_integer()}.
-type severity() :: error | warning.
-type diag() :: #{severity := severity(),
                  file := binary(),
                  pos := pos(),
                  message := binary()}.

-doc "构造一条错误。".
-spec error(binary(), pos(), iodata()) -> diag().
error(File, Pos, Msg) -> make(error, File, Pos, Msg).

-doc "构造一条警告。".
-spec warning(binary(), pos(), iodata()) -> diag().
warning(File, Pos, Msg) -> make(warning, File, Pos, Msg).

make(Sev, File, Pos, Msg) ->
    #{severity => Sev, file => File, pos => Pos,
      message => unicode:characters_to_binary(Msg)}.

-doc "格式化成 `file:line:col: error: message`。".
-spec format(diag()) -> binary().
format(#{severity := Sev, file := File, pos := {L, C}, message := Msg}) ->
    iolist_to_binary([File, $:, integer_to_binary(L), $:, integer_to_binary(C), ": ",
                      atom_to_binary(Sev), ": ", Msg]).

-doc "按文件、位置排序后逐条格式化，每条一行。".
-spec format_all([diag()]) -> binary().
format_all(Diags) ->
    Sorted = lists:sort(fun(#{file := F1, pos := P1}, #{file := F2, pos := P2}) ->
                                {F1, P1} =< {F2, P2}
                        end, Diags),
    iolist_to_binary([[format(D), $\n] || D <- Sorted]).

-doc "只取错误。".
-spec errors([diag()]) -> [diag()].
errors(Diags) -> [D || #{severity := error} = D <- Diags].

-doc "只取警告。".
-spec warnings([diag()]) -> [diag()].
warnings(Diags) -> [D || #{severity := warning} = D <- Diags].
