-module(bpc_parse).
-moduledoc """
.proto 语法分析：token 流 → AST。

递归下降，行为对照 protoc 的 `compiler/parser.cc`：
- 关键字都是上下文相关的（`message`、`option` 等只在语句开头才当关键字）；
- 一个语句出错时记录错误，跳过这个语句继续解析（以语句为单位做错误恢复）；
- 这一层只检查"这种语法版本不允许这种写法"；类型解析、选项含义、字段号范围等语义检查在中端。

## AST

每个节点都是带 `kind` 和 `pos`（`{Line, Col}`）的 map。消息、枚举、服务等的
`body` 保持源码顺序（descriptor 里的字段顺序就是声明顺序，oneof 成员与普通字段交错）。

```erlang
file      #{kind := file, name, syntax, syntax_pos, package, imports, options, defs, comments}
  syntax  :: proto2 | proto3 | {edition, 2023 | 2024 | 2026 | unstable}
  package :: undefined | #{name, pos}
  imports :: [#{path, modifier := none | public | weak | option, pos}]
  defs    :: [message | enum | service | extend]

message   #{kind := message, name, name_pos, visibility, body, pos}
  visibility :: default | export | local
  body    :: [field | group | oneof | message | enum | extend | extensions | reserved | option]
field     #{kind := field, label, type, type_pos, name, name_pos, number, number_pos, options, pos}
  label   :: none | optional | required | repeated
  type    :: {scalar, atom()} | {named, binary()} | {map, KeyType, ValueType}
group     #{kind := group, label, name, name_pos, type_pos, number, number_pos, options, body, pos}
oneof     #{kind := oneof, name, name_pos, body, pos}            % body: field | group | option
enum      #{kind := enum, name, name_pos, visibility, body, pos} % body: enum_value | option | reserved
enum_value #{kind := enum_value, name, name_pos, number, number_pos, options, pos}
service   #{kind := service, name, name_pos, body, pos}         % body: rpc | option
rpc       #{kind := rpc, name, name_pos, input, output, options, body, pos}   % body：有没有 { } 块
  input / output :: #{type := binary(), stream := boolean(), pos}   % pos：类型名位置
extend    #{kind := extend, extendee, extendee_pos, body, pos}  % body: field | group
extensions #{kind := extensions, ranges, range_pos, options, pos}
reserved  #{kind := reserved, ranges, range_pos, pos} | #{kind := reserved, names, pos}
  ranges  :: [{Start :: integer(), End :: integer() | max}]     % 闭区间，与源码写法一致
  range_pos :: [pos()]                                          % 每个范围起点的位置
  names   :: [#{name, pos}]
option    #{kind := option, name, name_pos, value, value_pos, pos}
  name    :: [{simple, binary()} | {ext, binary()}]
  value   :: {ident, binary()} | {neg_ident, binary()} | {int, integer()}
           | {float, float() | infinity | '-infinity'} | {string, binary()}
           | {aggregate, bpc_textfmt:message()}
```

类型名（`{named, Bin}`、extendee、rpc 的类型、`{ext, Bin}`）保留源码写法，
绝对名带前导点，例如 `<<".foo.Bar">>`。
""".

-export([parse_file/2, parse_string/3]).

-export_type([ast/0, syntax/0]).

-type syntax() :: proto2 | proto3 | {edition, 2023 | 2024 | 2026 | unstable}.
-type ast() :: #{kind := file, _ => _}.

-record(ps, {toks :: [bpc_scan:token()],
             file :: binary(),
             syntax = proto2 :: syntax(),
             opts :: map(),
             diags = [] :: [bpc_diag:diag()]}).

-define(SCALARS, [<<"double">>, <<"float">>, <<"int32">>, <<"int64">>, <<"uint32">>,
                  <<"uint64">>, <<"sint32">>, <<"sint64">>, <<"fixed32">>, <<"fixed64">>,
                  <<"sfixed32">>, <<"sfixed64">>, <<"bool">>, <<"string">>, <<"bytes">>]).

%% 嵌套深度上限（protoc 的 MaxMessageDeclarationNestingDepth 是 32）
-define(MAX_DEPTH, 32).

%%====================================================================
%% API
%%====================================================================

-doc """
读文件并解析。`Name` 是文件在 import 体系里的名字（例如 `<<"foo/bar.proto">>`），
用于诊断和 AST；`Path` 是磁盘路径。

选项：`experimental_editions`（布尔，缺省 false）——是否接受 UNSTABLE。
""".
-spec parse_file(file:filename_all(), map()) ->
    {ok, ast(), [bpc_diag:diag()]} | {error, [bpc_diag:diag()]}.
parse_file(Path, Opts) ->
    Name = maps:get(name, Opts, unicode:characters_to_binary(Path)),
    case file:read_file(Path) of
        {ok, Bin} ->
            parse_string(Bin, Name, Opts);
        {error, Reason} ->
            {error, [bpc_diag:error(Name, {1, 1},
                                    io_lib:format("Cannot read file: ~ts",
                                                  [file:format_error(Reason)]))]}
    end.

-doc """
解析一段 .proto 文本。成功返回 `{ok, Ast, Warnings}`；有任何错误返回
`{error, Diags}`（含警告）。
""".
-spec parse_string(binary(), binary(), map()) ->
    {ok, ast(), [bpc_diag:diag()]} | {error, [bpc_diag:diag()]}.
parse_string(Bin, Name, Opts) ->
    {Toks, Comments, ScanDiags} = bpc_scan:string(Bin, Name),
    S0 = #ps{toks = Toks, file = Name, opts = Opts, diags = lists:reverse(ScanDiags)},
    {Ast0, S} = p_file(S0),
    Ast = Ast0#{name => Name, comments => Comments},
    Diags = lists:reverse(S#ps.diags),
    case bpc_diag:errors(Diags) of
        [] -> {ok, Ast, Diags};
        _ -> {error, Diags}
    end.

%%====================================================================
%% 文件
%%====================================================================

p_file(S0) ->
    {Syntax, SyntaxPos, S1} = p_syntax(S0),
    S2 = S1#ps{syntax = Syntax},
    Acc0 = #{package => undefined, imports => [], options => [], defs => []},
    {Acc, S3} = top_loop(S2, Acc0),
    Ast = #{kind => file,
            syntax => Syntax,
            syntax_pos => SyntaxPos,
            package => maps:get(package, Acc),
            imports => lists:reverse(maps:get(imports, Acc)),
            options => lists:reverse(maps:get(options, Acc)),
            defs => lists:reverse(maps:get(defs, Acc))},
    {Ast, S3}.

%% 跳过开头的空语句后，看第一个语句是不是 syntax / edition。
p_syntax(S) ->
    case peek(S) of
        {sym, _, $;} ->
            p_syntax(skip(S));
        {ident, Pos, Kw} when Kw =:= <<"syntax">>; Kw =:= <<"edition">> ->
            try p_syntax_stmt(Kw, skip(S)) of
                {Syntax, S2} -> {Syntax, Pos, S2}
            catch
                throw:{perr, EPos, Msg} ->
                    {proto2, Pos, recover(add_err(S, EPos, Msg))}
            end;
        Tok ->
            Pos = tok_pos(Tok),
            Msg = io_lib:format(
                    "No syntax specified for the proto file: ~ts. Please use "
                    "'syntax = \"proto2\";' or 'syntax = \"proto3\";' to specify a syntax "
                    "version. (Defaulted to proto2 syntax.)", [S#ps.file]),
            {proto2, Pos, add_warn(S, Pos, Msg)}
    end.

p_syntax_stmt(Kw, S0) ->
    S1 = expect_sym($=, S0),
    {Value, VPos, S2} = expect_string(S1, "Expected syntax identifier."),
    S3 = expect_sym($;, S2),
    case Kw of
        <<"syntax">> ->
            case Value of
                <<"proto2">> -> {proto2, S3};
                <<"proto3">> -> {proto3, S3};
                _ -> fail(VPos, io_lib:format(
                                  "Unrecognized syntax identifier \"~ts\".  This parser "
                                  "only recognizes \"proto2\" and \"proto3\".", [Value]))
            end;
        <<"edition">> ->
            {edition(Value, VPos, S3), S3}
    end.

edition(<<"2023">>, _Pos, _S) -> {edition, 2023};
edition(<<"2024">>, _Pos, _S) -> {edition, 2024};
edition(<<"2026">>, _Pos, _S) -> {edition, 2026};
edition(<<"UNSTABLE">>, Pos, S) ->
    case maps:get(experimental_editions, S#ps.opts, false) of
        true -> {edition, unstable};
        false -> fail(Pos, "Edition UNSTABLE is later than the maximum supported edition 2026 "
                           "(enable experimental_editions to use it).")
    end;
edition(V, Pos, _S) ->
    fail(Pos, io_lib:format("Unknown edition \"~ts\".", [V])).

top_loop(S, Acc) ->
    case peek(S) of
        {eof, _} ->
            {Acc, S};
        _ ->
            try top_stmt(S, Acc) of
                {Acc2, S2} -> top_loop(S2, Acc2)
            catch
                throw:{perr, Pos, Msg} ->
                    top_loop(recover(add_err(S, Pos, Msg)), Acc)
            end
    end.

top_stmt(S, Acc) ->
    case peek(S) of
        {sym, _, $;} ->
            {Acc, skip(S)};
        {ident, Pos, <<"import">>} ->
            {Imp, S2} = p_import(skip(S), Pos, maps:get(imports, Acc)),
            {Acc#{imports := [Imp | maps:get(imports, Acc)]}, S2};
        {ident, Pos, <<"package">>} ->
            {Name, _NPos, S2} = full_ident(skip(S)),
            S3 = expect_sym($;, S2),
            case maps:get(package, Acc) of
                undefined ->
                    {Acc#{package := #{name => Name, pos => Pos}}, S3};
                _ ->
                    {Acc, add_err(S3, Pos, "Multiple package definitions.")}
            end;
        {ident, _, <<"option">>} ->
            {Opt, S2} = p_option_stmt(S),
            {Acc#{options := [Opt | maps:get(options, Acc)]}, S2};
        _ ->
            {Vis, S1} = p_visibility(S),
            case peek(S1) of
                {ident, _, <<"message">>} -> add_def(p_message(S1, Vis, 1), Acc);
                {ident, _, <<"enum">>} -> add_def(p_enum(S1, Vis), Acc);
                {ident, _, <<"service">>} when Vis =:= default -> add_def(p_service(S1), Acc);
                {ident, _, <<"extend">>} when Vis =:= default -> add_def(p_extend(S1, 1), Acc);
                Tok -> fail(tok_pos(Tok), "Expected top-level statement (e.g. \"message\").")
            end
    end.

add_def({Def, S}, Acc) ->
    {Acc#{defs := [Def | maps:get(defs, Acc)]}, S}.

p_import(S0, Pos, Prev) ->
    {Modifier, S1} =
        case peek(S0) of
            {ident, _, <<"public">>} -> {public, skip(S0)};
            {ident, _, <<"weak">>} -> {weak, skip(S0)};
            {ident, _, <<"option">>} -> {option, skip(S0)};
            _ -> {none, S0}
        end,
    {Path, _PPos, S2} = expect_string(S1, "Expected a string naming the file to import."),
    S3 = expect_sym($;, S2),
    S4 = case Modifier of
             weak ->
                 case edition_at_least(S3, 2024) of
                     true -> add_err(S3, Pos, "weak import is not supported in edition 2024 "
                                              "and above. Consider using option import instead.");
                     false -> S3
                 end;
             option ->
                 case edition_at_least(S3, 2024) of
                     true -> S3;
                     false -> add_err(S3, Pos, "option import is only supported in edition "
                                               "2024 and above.")
                 end;
             _ ->
                 case lists:any(fun(#{modifier := M}) -> M =:= option end, Prev) of
                     true -> add_err(S3, Pos, "imports should precede any option imports to "
                                              "ensure proto files can roundtrip.");
                     false -> S3
                 end
         end,
    {#{path => Path, modifier => Modifier, pos => Pos}, S4}.

%% export / local 只在 edition 2024 及以后才是关键字（与 protoc 一致）。
p_visibility(S) ->
    case {peek(S), edition_at_least(S, 2024)} of
        {{ident, Pos, Kw}, true} when Kw =:= <<"export">>; Kw =:= <<"local">> ->
            S1 = skip(S),
            case peek(S1) of
                {ident, _, K} when K =:= <<"message">>; K =:= <<"enum">> ->
                    {binary_to_atom(Kw), S1};
                _ ->
                    fail(Pos, "'local' and 'export' visibility modifiers are valid only on "
                              "'message' and 'enum'")
            end;
        _ ->
            {default, S}
    end.

%%====================================================================
%% message
%%====================================================================

p_message(S0, Vis, Depth) ->
    {ident, Pos, <<"message">>} = peek(S0),
    check_depth(Depth, Pos),
    {Name, NPos, S1} = expect_ident(skip(S0), "Expected message name."),
    {Body, S2} = message_block(S1, Depth),
    {#{kind => message, name => Name, name_pos => NPos, visibility => Vis,
       body => Body, pos => Pos}, S2}.

check_depth(Depth, Pos) when Depth > ?MAX_DEPTH ->
    fail(Pos, "Reached maximum recursion limit for nested messages.");
check_depth(_, _) ->
    ok.

message_block(S0, Depth) ->
    S1 = expect_sym(${, S0),
    body_loop(S1, fun(S) -> message_stmt(S, Depth) end).

%% 通用的 `{ stmt* }` 循环：遇到 `}` 结束；语句出错时跳过该语句继续。
body_loop(S, StmtFun) ->
    body_loop(S, StmtFun, []).

body_loop(S, StmtFun, Acc) ->
    case peek(S) of
        {sym, _, $}} ->
            {lists:reverse(Acc), skip(S)};
        {eof, Pos} ->
            fail(Pos, "Reached end of input (missing \"}\").");
        _ ->
            try StmtFun(S) of
                {skip, S2} -> body_loop(S2, StmtFun, Acc);
                {Node, S2} -> body_loop(S2, StmtFun, [Node | Acc])
            catch
                throw:{perr, Pos, Msg} ->
                    body_loop(recover(add_err(S, Pos, Msg)), StmtFun, Acc)
            end
    end.

message_stmt(S, Depth) ->
    case peek(S) of
        {sym, _, $;} -> {skip, skip(S)};
        {ident, _, <<"enum">>} -> p_enum(S, default);
        {ident, _, <<"message">>} -> p_message(S, default, Depth + 1);
        {ident, _, <<"extensions">>} -> p_extensions(S);
        {ident, _, <<"reserved">>} -> p_reserved(S, message);
        {ident, _, <<"extend">>} -> p_extend(S, Depth + 1);
        {ident, _, <<"option">>} -> p_option_stmt(S);
        {ident, _, <<"oneof">>} -> p_oneof(S, Depth);
        {ident, _, Kw} when Kw =:= <<"export">>; Kw =:= <<"local">> ->
            case p_visibility(S) of
                {default, _} -> p_field(S, message, Depth);
                {Vis, S1} ->
                    case peek(S1) of
                        {ident, _, <<"message">>} -> p_message(S1, Vis, Depth + 1);
                        {ident, _, <<"enum">>} -> p_enum(S1, Vis)
                    end
            end;
        _ -> p_field(S, message, Depth)
    end.

%%--------------------------------------------------------------------
%% 字段

%% Ctx :: message | extend | oneof
p_field(S0, Ctx, Depth) ->
    Pos = tok_pos(peek(S0)),
    {Label, S1} = p_label(S0, Ctx),
    case peek(S1) of
        {ident, _, <<"map">>} ->
            case peek2(S1) of
                {sym, _, $<} -> p_map_field(skip(S1), Pos, tok_pos(peek(S1)), Label, Ctx);
                _ -> p_plain_field(S1, Pos, Label, Ctx)
            end;
        {ident, GPos, <<"group">>} ->
            case peek2(S1) of
                {ident, _, _} -> p_group(skip(S1), Pos, GPos, Label, Ctx, Depth);
                _ -> p_plain_field(S1, Pos, Label, Ctx)
            end;
        _ ->
            p_plain_field(S1, Pos, Label, Ctx)
    end.

p_label(S, Ctx) ->
    case peek(S) of
        {ident, Pos, Kw} when Kw =:= <<"optional">>; Kw =:= <<"required">>;
                              Kw =:= <<"repeated">> ->
            Label = binary_to_atom(Kw),
            S1 = skip(S),
            S2 = case {Ctx, Label, S#ps.syntax} of
                     {oneof, _, _} ->
                         add_err(S1, Pos, "Fields in oneofs must not have labels "
                                          "(required / optional / repeated).");
                     {_, optional, {edition, _}} ->
                         add_err(S1, Pos, "Label \"optional\" is not supported in editions. "
                                          "By default, all singular fields have presence "
                                          "unless features.field_presence is set.");
                     {_, required, {edition, _}} ->
                         add_err(S1, Pos, "Label \"required\" is not supported in editions, "
                                          "use features.field_presence = LEGACY_REQUIRED.");
                     _ ->
                         S1
                 end,
            {Label, S2};
        _ ->
            {none, S}
    end.

p_map_field(S0, Pos, TPos, Label, Ctx) ->
    case {Ctx, Label} of
        {oneof, _} -> fail(Pos, "Map fields are not allowed in oneofs.");
        {extend, _} -> fail(Pos, "Map fields are not allowed to be extensions.");
        {_, none} -> ok;
        _ -> fail(Pos, "Field labels (required/optional/repeated) are not allowed on "
                       "map fields.")
    end,
    S1 = expect_sym($<, S0),
    {KeyType, S2} = p_type(S1),
    S3 = expect_sym($,, S2),
    {ValueType, S4} = p_type(S3),
    S5 = expect_sym($>, S4),
    field_rest(S5, Pos, TPos, none, {map, KeyType, ValueType}).

p_plain_field(S0, Pos, Label, Ctx) ->
    S1 = case {Label, Ctx, S0#ps.syntax} of
             {none, C, proto2} when C =/= oneof ->
                 add_err(S0, Pos, "Expected \"required\", \"optional\", or \"repeated\".");
             _ -> S0
         end,
    TPos = tok_pos(peek(S1)),
    {Type, S2} = p_type(S1),
    field_rest(S2, Pos, TPos, Label, Type).

field_rest(S0, Pos, TPos, Label, Type) ->
    {Name, NPos, S1} = expect_ident(S0, "Expected field name."),
    S2 = expect_sym($=, S1, "Missing field number."),
    NumPos = tok_pos(peek(S2)),
    {Number, S3} = expect_int(S2, "Expected field number."),
    {Opts, S4} = p_field_options(S3),
    S5 = expect_sym($;, S4),
    {#{kind => field, label => Label, type => Type, type_pos => TPos, name => Name,
       name_pos => NPos, number => Number, number_pos => NumPos, options => Opts, pos => Pos},
     S5}.

p_group(S0, Pos, GPos, Label, Ctx, Depth) ->
    S1 = case S0#ps.syntax of
             proto2 -> S0;
             proto3 -> add_err(S0, GPos, "Groups are not supported in proto3 syntax.");
             {edition, _} ->
                 add_err(S0, GPos, "Group syntax is no longer supported in editions. To get "
                                   "group behavior you can specify features.message_encoding "
                                   "= DELIMITED on a message field.")
         end,
    S2 = case {Label, Ctx, S1#ps.syntax} of
             {none, C, proto2} when C =/= oneof ->
                 add_err(S1, Pos, "Expected \"required\", \"optional\", or \"repeated\".");
             _ -> S1
         end,
    {Name, NPos, S3} = expect_ident(S2, "Expected group name."),
    S4 = case Name of
             <<First, _/binary>> when First >= $A, First =< $Z -> S3;
             _ -> add_err(S3, NPos, "Group names must start with a capital letter.")
         end,
    S5 = expect_sym($=, S4, "Missing field number."),
    NumPos = tok_pos(peek(S5)),
    {Number, S6} = expect_int(S5, "Expected field number."),
    {Opts, S7} = p_field_options(S6),
    case peek(S7) of
        {sym, _, ${} ->
            %% protoc 36.2 的解析器不限制 group 的嵌套深度（主干后来加了 limit_group_nesting_），
            %% 过深时由 build 阶段报错
            {Body, S8} = message_block(S7, Depth),
            {#{kind => group, label => Label, name => Name, name_pos => NPos, type_pos => GPos,
               number => Number, number_pos => NumPos, options => Opts, body => Body,
               pos => Pos}, S8};
        Tok ->
            fail(tok_pos(Tok), "Missing group body.")
    end.

p_type(S) ->
    case peek(S) of
        {ident, _, Name} ->
            case scalar(Name, S) of
                {ok, T} -> {{scalar, T}, skip(S)};
                false -> {TypeName, S2} = type_name(S), {{named, TypeName}, S2}
            end;
        {sym, _, $.} ->
            {TypeName, S2} = type_name(S),
            {{named, TypeName}, S2};
        Tok ->
            fail(tok_pos(Tok), "Expected type name.")
    end.

%% 标量类型名。edition UNSTABLE 换一张表（protoc ShouldUseFixedWireForIntTypes）：
%% int32 / int64 / uint32 / uint64 改成定长编码，变长与 zigzag 用新名字，
%% fixed* / sfixed* / sint* 这些旧名字不再是标量（当作类型名查找）。
scalar(Name, #ps{syntax = {edition, unstable}}) ->
    case Name of
        <<"int32">> -> {ok, sfixed32};
        <<"int64">> -> {ok, sfixed64};
        <<"uint32">> -> {ok, fixed32};
        <<"uint64">> -> {ok, fixed64};
        <<"varint32">> -> {ok, int32};
        <<"varint64">> -> {ok, int64};
        <<"uvarint32">> -> {ok, uint32};
        <<"uvarint64">> -> {ok, uint64};
        <<"zigzag32">> -> {ok, sint32};
        <<"zigzag64">> -> {ok, sint64};
        _ when Name =:= <<"double">>; Name =:= <<"float">>; Name =:= <<"bool">>;
               Name =:= <<"string">>; Name =:= <<"bytes">> -> {ok, binary_to_atom(Name)};
        _ -> false
    end;
scalar(Name, _S) ->
    case lists:member(Name, ?SCALARS) of
        true -> {ok, binary_to_atom(Name)};
        false -> false
    end.

%% [ "." ] ident { "." ident }，保留前导点。
type_name(S) ->
    case peek(S) of
        {sym, _, $.} ->
            {Name, _Pos, S2} = full_ident(skip(S)),
            {<<$., Name/binary>>, S2};
        _ ->
            {Name, _Pos, S2} = full_ident(S),
            {Name, S2}
    end.

p_field_options(S) ->
    case peek(S) of
        {sym, _, $[} ->
            option_list(skip(S), []);
        _ ->
            {[], S}
    end.

option_list(S0, Acc) ->
    Pos = tok_pos(peek(S0)),
    {Name, S1} = option_name(S0),
    S2 = expect_sym($=, S1),
    VPos = tok_pos(peek(S2)),
    {Value, S3} = p_constant(S2),
    Opt = #{kind => option, name => Name, value => Value, pos => Pos, name_pos => Pos,
            value_pos => VPos},
    case next(S3) of
        {{sym, _, $,}, S4} -> option_list(S4, [Opt | Acc]);
        {{sym, _, $]}, S4} -> {lists:reverse([Opt | Acc]), S4};
        {Tok, _} -> fail(tok_pos(Tok), "Expected \",\" or \"]\".")
    end.

%%--------------------------------------------------------------------
%% oneof

p_oneof(S0, Depth) ->
    {ident, Pos, <<"oneof">>} = peek(S0),
    {Name, NPos, S1} = expect_ident(skip(S0), "Expected oneof name."),
    S2 = expect_sym(${, S1),
    {Body, S3} = body_loop(S2, fun(S) -> oneof_stmt(S, Depth) end),
    {#{kind => oneof, name => Name, name_pos => NPos, body => Body, pos => Pos}, S3}.

oneof_stmt(S, Depth) ->
    case peek(S) of
        {sym, _, $;} -> {skip, skip(S)};
        {ident, _, <<"option">>} -> p_option_stmt(S);
        _ -> p_field(S, oneof, Depth)
    end.

%%--------------------------------------------------------------------
%% extensions / reserved

p_extensions(S0) ->
    {ident, Pos, _} = peek(S0),
    {Ranges, RPos, S1} = ranges(skip(S0), message),
    {Opts, S2} = p_field_options(S1),
    S3 = expect_sym($;, S2),
    {#{kind => extensions, ranges => Ranges, range_pos => RPos, options => Opts, pos => Pos},
     S3}.

%% Owner :: message | enum。enum 的范围允许负数。
p_reserved(S0, Owner) ->
    {ident, Pos, _} = peek(S0),
    S1 = skip(S0),
    case peek(S1) of
        {string, _, _} ->
            S2 = case S1#ps.syntax of
                     {edition, _} ->
                         add_err(S1, Pos, "Reserved names must be identifiers in editions, "
                                          "not string literals.");
                     _ -> S1
                 end,
            {Names, S3} = reserved_names(S2, fun string_name/1),
            {#{kind => reserved, names => Names, pos => Pos}, expect_sym($;, S3)};
        {ident, _, _} ->
            S2 = case S1#ps.syntax of
                     {edition, _} -> S1;
                     _ -> add_err(S1, Pos, "Reserved names must be string literals. (Only "
                                           "editions supports identifiers.)")
                 end,
            {Names, S3} = reserved_names(S2, fun ident_name/1),
            {#{kind => reserved, names => Names, pos => Pos}, expect_sym($;, S3)};
        _ ->
            {Ranges, RPos, S2} = ranges(S1, Owner),
            {#{kind => reserved, ranges => Ranges, range_pos => RPos, pos => Pos},
             expect_sym($;, S2)}
    end.

string_name(S) ->
    {Name, Pos, S2} = expect_string(S, "Expected field name."),
    {#{name => Name, pos => Pos}, S2}.

ident_name(S) ->
    {Name, Pos, S2} = expect_ident(S, "Expected field name."),
    {#{name => Name, pos => Pos}, S2}.

reserved_names(S0, One) ->
    {N, S1} = One(S0),
    case peek(S1) of
        {sym, _, $,} ->
            {Rest, S2} = reserved_names(skip(S1), One),
            {[N | Rest], S2};
        _ ->
            {[N], S1}
    end.

%% 返回 {[{Start, End}], [起点位置], S}
ranges(S0, Owner) ->
    RPos = tok_pos(peek(S0)),
    {R, S1} = range(S0, Owner),
    case peek(S1) of
        {sym, _, $,} ->
            {Rest, RestPos, S2} = ranges(skip(S1), Owner),
            {[R | Rest], [RPos | RestPos], S2};
        _ ->
            {[R], [RPos], S1}
    end.

range(S0, Owner) ->
    {Start, S1} = range_int(S0, Owner),
    case peek(S1) of
        {ident, _, <<"to">>} ->
            S2 = skip(S1),
            case peek(S2) of
                {ident, _, <<"max">>} -> {{Start, max}, skip(S2)};
                _ -> {End, S3} = range_int(S2, Owner), {{Start, End}, S3}
            end;
        _ ->
            {{Start, Start}, S1}
    end.

range_int(S, enum) -> expect_signed_int(S, "Expected integer.");
range_int(S, message) -> expect_int(S, "Expected field number range.").

%%====================================================================
%% enum
%%====================================================================

p_enum(S0, Vis) ->
    {ident, Pos, <<"enum">>} = peek(S0),
    {Name, NPos, S1} = expect_ident(skip(S0), "Expected enum name."),
    S2 = expect_sym(${, S1),
    {Body, S3} = body_loop(S2, fun enum_stmt/1),
    {#{kind => enum, name => Name, name_pos => NPos, visibility => Vis,
       body => Body, pos => Pos}, S3}.

enum_stmt(S) ->
    case peek(S) of
        {sym, _, $;} -> {skip, skip(S)};
        {ident, _, <<"option">>} -> p_option_stmt(S);
        {ident, _, <<"reserved">>} -> p_reserved(S, enum);
        _ -> p_enum_value(S)
    end.

p_enum_value(S0) ->
    {Name, NPos, S1} = expect_ident(S0, "Expected enum constant name."),
    S2 = expect_sym($=, S1, "Missing numeric value for enum constant."),
    NumPos = tok_pos(peek(S2)),
    {Number, S3} = expect_signed_int(S2, "Expected integer."),
    {Opts, S4} = p_field_options(S3),
    S5 = expect_sym($;, S4),
    {#{kind => enum_value, name => Name, name_pos => NPos, number => Number,
       number_pos => NumPos, options => Opts, pos => NPos}, S5}.

%%====================================================================
%% service
%%====================================================================

p_service(S0) ->
    {ident, Pos, <<"service">>} = peek(S0),
    {Name, NPos, S1} = expect_ident(skip(S0), "Expected service name."),
    S2 = expect_sym(${, S1),
    {Body, S3} = body_loop(S2, fun service_stmt/1),
    {#{kind => service, name => Name, name_pos => NPos, body => Body, pos => Pos}, S3}.

service_stmt(S) ->
    case peek(S) of
        {sym, _, $;} -> {skip, skip(S)};
        {ident, _, <<"option">>} -> p_option_stmt(S);
        {ident, _, <<"rpc">>} -> p_rpc(S);
        Tok -> fail(tok_pos(Tok), "Expected \"rpc\".")
    end.

p_rpc(S0) ->
    {ident, Pos, <<"rpc">>} = peek(S0),
    {Name, NPos, S1} = expect_ident(skip(S0), "Expected method name."),
    {Input, S2} = rpc_type(S1),
    S3 = case peek(S2) of
             {ident, _, <<"returns">>} -> skip(S2);
             Tok -> fail(tok_pos(Tok), "Expected \"returns\".")
         end,
    {Output, S4} = rpc_type(S3),
    {Opts, Body, S5} =
        case peek(S4) of
            {sym, _, ${} ->
                {O, SB} = body_loop(skip(S4), fun rpc_stmt/1),
                {O, true, SB};
            _ ->
                {[], false, expect_sym($;, S4)}
        end,
    %% body 记下有没有 { } 块：protoc 对带块的方法总会输出（可能为空的）MethodOptions
    {#{kind => rpc, name => Name, name_pos => NPos, input => Input, output => Output,
       options => Opts, body => Body, pos => Pos}, S5}.

rpc_type(S0) ->
    S1 = expect_sym($(, S0),
    {Stream, S2} =
        case {peek(S1), peek2(S1)} of
            {{ident, _, <<"stream">>}, {sym, _, $)}} -> {false, S1};   % 类型名就叫 stream
            {{ident, _, <<"stream">>}, _} -> {true, skip(S1)};
            _ -> {false, S1}
        end,
    TPos = tok_pos(peek(S2)),
    {Type, S3} = type_name(S2),
    S4 = expect_sym($), S3),
    {#{type => Type, stream => Stream, pos => TPos}, S4}.

rpc_stmt(S) ->
    case peek(S) of
        {sym, _, $;} -> {skip, skip(S)};
        {ident, _, <<"option">>} -> p_option_stmt(S);
        Tok -> fail(tok_pos(Tok), "Expected \"option\".")
    end.

%%====================================================================
%% extend
%%====================================================================

p_extend(S0, Depth) ->
    {ident, Pos, <<"extend">>} = peek(S0),
    EPos = tok_pos(peek2(S0)),
    {Extendee, S1} = type_name(skip(S0)),
    S2 = expect_sym(${, S1),
    {Body, S3} = body_loop(S2, fun(S) -> extend_stmt(S, Depth) end),
    {#{kind => extend, extendee => Extendee, extendee_pos => EPos, body => Body, pos => Pos},
     S3}.

extend_stmt(S, Depth) ->
    case peek(S) of
        {sym, _, $;} -> {skip, skip(S)};
        _ -> p_field(S, extend, Depth)
    end.

%%====================================================================
%% option
%%====================================================================

p_option_stmt(S0) ->
    {ident, Pos, <<"option">>} = peek(S0),
    NPos = tok_pos(peek2(S0)),
    {Name, S1} = option_name(skip(S0)),
    S2 = expect_sym($=, S1),
    VPos = tok_pos(peek(S2)),
    {Value, S3} = p_constant(S2),
    S4 = expect_sym($;, S3),
    {#{kind => option, name => Name, value => Value, pos => Pos, name_pos => NPos,
       value_pos => VPos}, S4}.

%% optionName = ( ident | "(" ["."] fullIdent ")" ) { "." ( ident | "(" ... ")" ) }
option_name(S0) ->
    {Seg, S1} = option_name_part(S0),
    case peek(S1) of
        {sym, _, $.} ->
            {Rest, S2} = option_name(skip(S1)),
            {[Seg | Rest], S2};
        _ ->
            {[Seg], S1}
    end.

option_name_part(S) ->
    case peek(S) of
        {sym, _, $(} ->
            {Name, S2} = type_name(skip(S)),
            {{ext, Name}, expect_sym($), S2)};
        {ident, _, Name} ->
            {{simple, Name}, skip(S)};
        Tok ->
            fail(tok_pos(Tok), "Expected identifier.")
    end.

%% constant = fullIdent | [ "-" | "+" ] intLit | [ "-" | "+" ] floatLit
%%          | [ "-" ] ( "inf" | "nan" ) | strLit | boolLit | "{" textformat "}"
p_constant(S) ->
    case peek(S) of
        {sym, _, Sign} when Sign =:= $-; Sign =:= $+ ->
            S1 = skip(S),
            case next(S1) of
                {{int, _, I}, S2} when Sign =:= $- -> {{int, -I}, S2};
                {{int, _, I}, S2} -> {{int, I}, S2};
                {{float, _, F}, S2} when Sign =:= $- -> {{float, negate(F)}, S2};
                {{float, _, F}, S2} -> {{float, F}, S2};
                {{ident, _, Id}, S2} when Sign =:= $-, (Id =:= <<"inf">> orelse
                                                        Id =:= <<"nan">>) ->
                    {{neg_ident, Id}, S2};
                {{ident, _, Id}, S2} when Id =:= <<"inf">>; Id =:= <<"nan">> ->
                    {{ident, Id}, S2};
                {Tok, _} -> fail(tok_pos(Tok), "Expected number.")
            end;
        {int, _, I} -> {{int, I}, skip(S)};
        {float, _, F} -> {{float, F}, skip(S)};
        {string, _, _} -> {Str, _Pos, S2} = expect_string(S, "Expected string."),
                          {{string, Str}, S2};
        {ident, _, _} -> {Id, _Pos, S2} = full_ident(S), {{ident, Id}, S2};
        {sym, _, ${} ->
            {Fields, Toks} = bpc_textfmt:message(tl(S#ps.toks), $}),
            {{aggregate, Fields}, S#ps{toks = Toks}};
        Tok ->
            fail(tok_pos(Tok), "Expected option value.")
    end.

negate(infinity) -> '-infinity';
negate(F) -> -F.

%%====================================================================
%% token 工具
%%====================================================================

peek(#ps{toks = [T | _]}) -> T.

peek2(#ps{toks = [_, T | _]}) -> T;
peek2(#ps{toks = [T]}) -> T.

next(#ps{toks = [{eof, _} = T]} = S) -> {T, S};
next(#ps{toks = [T | R]} = S) -> {T, S#ps{toks = R}}.

skip(S) -> element(2, next(S)).

tok_pos({eof, Pos}) -> Pos;
tok_pos(T) -> element(2, T).

fail(Pos, Msg) -> throw({perr, Pos, Msg}).

expect_sym(C, S) ->
    expect_sym(C, S, io_lib:format("Expected \"~c\".", [C])).

expect_sym(C, S, Msg) ->
    case next(S) of
        {{sym, _, C}, S2} -> S2;
        {Tok, _} -> fail(tok_pos(Tok), Msg)
    end.

expect_ident(S, Msg) ->
    case next(S) of
        {{ident, Pos, Id}, S2} -> {Id, Pos, S2};
        {Tok, _} -> fail(tok_pos(Tok), Msg)
    end.

%% 相邻字符串字面量拼接。
expect_string(S, Msg) ->
    case next(S) of
        {{string, Pos, Str}, S2} -> concat_strings(S2, Pos, Str);
        {Tok, _} -> fail(tok_pos(Tok), Msg)
    end.

concat_strings(S, Pos, Acc) ->
    case peek(S) of
        {string, _, More} -> concat_strings(skip(S), Pos, <<Acc/binary, More/binary>>);
        _ -> {Acc, Pos, S}
    end.

expect_int(S, Msg) ->
    case next(S) of
        {{int, _, I}, S2} -> {I, S2};
        {Tok, _} -> fail(tok_pos(Tok), Msg)
    end.

expect_signed_int(S, Msg) ->
    case peek(S) of
        {sym, _, $-} -> {I, S2} = expect_int(skip(S), Msg), {-I, S2};
        _ -> expect_int(S, Msg)
    end.

full_ident(S0) ->
    {First, Pos, S1} = expect_ident(S0, "Expected identifier."),
    full_ident_rest(S1, First, Pos).

full_ident_rest(S, Acc, Pos) ->
    case {peek(S), peek2(S)} of
        {{sym, _, $.}, {ident, _, Id}} ->
            full_ident_rest(skip(skip(S)), <<Acc/binary, $., Id/binary>>, Pos);
        {{sym, _, $.}, Tok} ->
            fail(tok_pos(Tok), "Expected identifier.");
        _ ->
            {Acc, Pos, S}
    end.

edition_at_least(#ps{syntax = {edition, unstable}}, _N) -> true;
edition_at_least(#ps{syntax = {edition, E}}, N) -> E >= N;
edition_at_least(_, _) -> false.

add_err(S, Pos, Msg) ->
    S#ps{diags = [bpc_diag:error(S#ps.file, Pos, Msg) | S#ps.diags]}.

add_warn(S, Pos, Msg) ->
    S#ps{diags = [bpc_diag:warning(S#ps.file, Pos, Msg) | S#ps.diags]}.

%% 错误恢复：从语句开头起跳到语句结束。
%% 遇到深度 0 的 `;` 吃掉并停；遇到深度 0 的 `{...}` 吃掉整块并停；
%% 遇到深度 0 的 `}`（外层块的结束）不吃，停。至少前进一个 token。
recover(S) ->
    case peek(S) of
        {eof, _} -> S;
        {sym, _, $}} -> skip(S);
        _ -> recover(S, 0)
    end.

recover(S, Depth) ->
    case next(S) of
        {{eof, _}, S2} -> S2;
        {{sym, _, $;}, S2} when Depth =:= 0 -> S2;
        {{sym, _, ${}, S2} -> recover(S2, Depth + 1);
        {{sym, _, $}}, S2} when Depth =:= 1 -> after_block(S2);
        {{sym, _, $}}, _S2} when Depth =:= 0 -> S;
        {{sym, _, $}}, S2} -> recover(S2, Depth - 1);
        {_, S2} -> recover(S2, Depth)
    end.

%% 块之后可能紧跟 `;`（如 rpc Foo(...) returns (...) {};），一并吃掉。
after_block(S) ->
    case peek(S) of
        {sym, _, $;} -> skip(S);
        _ -> S
    end.
