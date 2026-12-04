# beamai_protoc：.proto 编译器设计

状态：草案（2026-12-02）
上级：[00-overview.md](00-overview.md)

## 1. 原则

- **从零实现，参照 gpb 的结构，不复制代码**。值得参照的有：手写递归下降语法器、按职责拆分的代码生成模块（编码 / 解码 / 合并 / 校验 / 内省 / JSON）、内省 API 的形态。
- **以 `descriptor.proto` 为准**：内部 IR 就是 FileDescriptorProto 的结构，再附加解析后的特性。protoc 能输出的 descriptor，我们都能输出同样的内容，这样才能逐字段对拍。
- **语义只看特性，不看 syntax**：proto2/proto3 在特性解析阶段换算成等价的特性集。之后的校验和代码生成只读解析后的特性，不再判断 `syntax`。
- **错误要全**：一次编译尽量收集全部错误，统一格式为 `file:line:col: error|warning: message`。
- **支持窗口**：最低 `EDITION_PROTO2`，最高 `EDITION_2026`（与 protoc 36.2 的 `ProtocMaximumEdition` 一致；Edition 2026 随 36.x 于 2026 Q3 发布）。`EDITION_UNSTABLE` 只在打开 `experimental_editions` 选项后才接受。

## 2. 流水线与模块

```
.proto 文本
  │ bpc_scan            词法：token 流，带 {Line, Col}
  ▼
  │ bpc_parse           递归下降：每个文件一棵 AST
  ▼
  │ bpc_imports         查找路径、内置 proto 目录、读文件并解析
  ▼
  │ bpc_front           总控：照 protoc BuildFile 深度优先，先建依赖再建本文件；
  │                     每个文件的阶段顺序、闸门（前一步有错就不做后一步）与 protoc 相同
  │   bpc_ir              AST → IR（FileDescriptorProto 形态的 map），类型名照原样
  │   bpc_build           build 阶段：按 descriptor 数组顺序登记符号 + 同期检查
  │   bpc_symbols         符号表：全限定名 → 定义；重名检测；C++ 作用域查找
  │   bpc_link            cross-link：解析类型 / extendee / rpc 类型、可见性、字段号查重
  │   bpc_options         选项解释：内置选项 + 自定义选项（扩展），聚合值解析
  │     bpc_textfmt         text format 子集（只服务聚合值）
  │   bpc_features        特性解析：edition 缺省值 → 逐级继承合并；生命周期校验
  │   bpc_validate        语义校验（§6）：ValidateOptions、map 冲突、命名、上限、可见性规则
  │   bpc_locs            源码位置表（IR 不带位置，诊断从这里取 protoc 报的那个 token）
  ▼
  │ bpc_gen_erl         代码生成总控：module / hrl
  │   bpc_gen_types       -type 声明
  │   bpc_gen_encode      编码
  │   bpc_gen_decode      解码
  │   bpc_gen_merge       合并
  │   bpc_gen_verify      校验（可选）
  │   bpc_gen_json        JSON 编解码
  │   bpc_gen_introspect  内省、descriptor、服务元数据
  ▼
.erl / .hrl
```

对外接口模块是 `beamai_protoc`，见 §9。模块前缀用 `bpc_`，比 app 全名短。

## 3. 词法（bpc_scan）

- token 种类：`{ident, Pos, Bin}`、`{int, Pos, Int, Text}`（十进制、八进制、十六进制，原文保留，用来报 "数值超范围"）、`{float, Pos, Float | inf | nan, Text}`、`{str, Pos, Bin}`（转义已展开：`\a\b\f\n\r\t\v\\\'\"`、八进制、`\xHH`、`\uXXXX`、`\UXXXXXXXX`）、`{sym, Pos, Char}`。
- 相邻字符串字面量按规范拼接（`"a" "b"`）。
- 注释：`//` 和 `/* */` 都保留在旁路，用来生成 `SourceCodeInfo`（`leading_comments` / `trailing_comments` / `leading_detached_comments`）。第一版只用于 `-doc`，不输出 SourceCodeInfo。
- 输入必须是 UTF-8。BOM 跳过。

## 4. 语法（bpc_parse）

### 4.1 覆盖面

| 语法 | proto2 | proto3 | 2023 | 2024 |
|---|---|---|---|---|
| `syntax = "..."` / `edition = "..."` | ✓ | ✓ | edition | edition |
| `import` / `import public` | ✓ | ✓ | ✓ | ✓ |
| `import weak` | ✓ | ✓ | ✓ | ✗（报错） |
| `import option` | ✗ | ✗ | ✗ | ✓ |
| `required` | ✓ | ✗ | ✗（改用 `features.field_presence = LEGACY_REQUIRED`） | ✗ |
| `optional` 标签 | ✓ | ✓（显式存在性） | ✗ | ✗ |
| `group` | ✓ | ✗ | ✗（改用 `DELIMITED`） | ✗ |
| `[default = ...]` | ✓ | ✗ | ✓ | ✓ |
| `extensions` / `extend` | ✓ | 只能 extend 自定义选项 | ✓ | ✓ |
| `reserved` 名字 | 字符串 | 字符串 | 标识符 | 标识符 |
| `export` / `local` | ✗ | ✗ | ✗ | ✓ |
| `option features.x = ...` | ✗ | ✗ | ✓ | ✓ |
| map / oneof / enum / service / stream | ✓ | ✓ | ✓ | ✓ |
| extension declarations（`extensions 4 to 1000 [declaration = {...}]`） | ✓ | — | ✓ | ✓ |

语法器只负责把四种写法都解析成同一棵 AST，并对"这种语法不允许该写法"给出带位置的错误。语法表直接照抄 `reference/protobuf/*-spec.md` 的 EBNF。

### 4.2 AST

用 map 表示，每个节点都带 `kind` 和 `pos => {Line, Col}`（列按字节计，从 1 起）。消息、枚举、服务等的 `body` 是**源码顺序的列表**：descriptor 里字段的顺序就是声明顺序，oneof 成员和普通字段交错出现，所以不拆成按类别分组的键。完整说明在 `bpc_parse` 的 moduledoc 里。

```erlang
file       #{kind => file, name, syntax, syntax_pos, package, imports, options, defs, comments}
  syntax   :: proto2 | proto3 | {edition, 2023 | 2024 | 2026 | unstable}
  imports  :: [#{path, modifier => none | public | weak | option, pos}]
message    #{kind => message, name, name_pos, visibility => default | export | local, body, pos}
  body     :: [field | group | oneof | message | enum | extend | extensions | reserved | option]
field      #{kind => field, label => none | optional | required | repeated,
             type => {scalar, int32 | ...} | {named, <<"a.B">>} | {map, K, V},
             name, name_pos, number, options, pos}
group      #{kind => group, label, name, name_pos, number, options, body, pos}
oneof      #{kind => oneof, name, name_pos, body, pos}
enum       #{kind => enum, name, name_pos, visibility, body, pos}   % enum_value | option | reserved
service    #{kind => service, name, name_pos, body, pos}            % rpc | option
rpc        #{kind => rpc, name, name_pos, input => #{type, stream}, output => #{type, stream}, options, pos}
extend     #{kind => extend, extendee, body, pos}
extensions #{kind => extensions, ranges => [{Start, End | max}], options, pos}
reserved   #{kind => reserved, ranges, pos} | #{kind => reserved, names => [#{name, pos}], pos}
option     #{kind => option, name => [{simple, Bin} | {ext, Bin}], value, pos}
  value    :: {ident, Bin} | {neg_ident, Bin} | {int, I} | {float, F | infinity | '-infinity'}
            | {string, Bin} | {aggregate, bpc_textfmt:message()}
```

- 类型名保留源码写法，绝对名带前导点（`<<".foo.Bar">>`），到中端才解析。
- 范围一律是闭区间（与源码写法一致），换算成 descriptor 的半开区间在 IR 阶段做。
- map 和 group 在 AST 里保持原样，到 IR 阶段才展开成合成的 `XxxEntry` 消息或嵌套消息加 `TYPE_GROUP` 字段，与 protoc 一致。
- 关键字都是上下文相关的，判断方式照 protoc 的 parser.cc：`export` / `local` 只在 2024 及以后才当关键字；`map` 后面紧跟 `<` 才是 map 字段；`group` 后面跟标识符才是 group；`rpc M(stream)` 里的 `stream` 是类型名。
- 嵌套深度上限 32（protoc 的 MaxMessageDeclarationNestingDepth）。

## 5. 中端

### 5.1 import（bpc_imports）

- 查找路径：先 `-I` 列表，再看内置的 `beamai_protobuf/priv/proto`（WKT、descriptor.proto、`google/rpc/*`）。路径解析后要规范化，同一个文件只编一次。
- 规则：
  - 直接依赖的符号可见。
  - `import public` 往外传递：A import B，B import public C，则 A 也能看到 C。
  - `import option` 的符号**只能用在选项里**，不能当字段类型。
  - `import weak` 只在 2024 之前接受，当作普通 import 处理。
- 成环报错，并给出环路径。
- 未使用的 import 报警告（protoc 也是这样）。

### 5.2 名字解析（bpc_symbols / bpc_build / bpc_link）

- 符号表的键是全限定名（不带前导点），值是 `{Kind, File, AstPath}`。包名的每一级也登记为 package 符号，用于冲突检测。
- 类型引用解析按 protoc 的 C++ 作用域规则：
  - 以 `.` 开头是绝对名。
  - 否则从最内层作用域往外逐层找**第一段**名字；找到后，剩下的部分必须在它下面解析成功，失败就报错，不再往外层继续找。这是 protoc 的行为，gpb 没做对。
  - 字段类型只能解析到 message 或 enum。
- `extend` 的目标必须是 message，扩展号必须落在目标的 `extensions` 范围里。如果目标有 declaration，名字和类型要与 declaration 一致。
- Edition 2024 符号可见性：按 `default_symbol_visibility`（缺省 `EXPORT_TOP_LEVEL`）和 `export` / `local` 关键字算出每个 message、enum 是否导出；跨文件引用 `local` 符号报错；`STRICT` 下嵌套类型不可 export（有一个特例：`message { enum {} reserved 1 to max; }`）。

### 5.3 选项解释（bpc_options / bpc_textfmt）

与 protoc 的 OptionInterpreter 对应：

1. 选项名第一段是 `(ext)` 时，按扩展解析：扩展的 extendee 必须是对应的 `*Options` 消息，比如字段选项要求 `google.protobuf.FieldOptions`。
2. 内置选项（`packed`、`deprecated`、`json_name`、`default`、`map_entry`、`features.*`、`retention`、`targets` 等）按 descriptor.proto 里 `*Options` 的字段定义做类型检查。
3. 点分路径（`(foo).bar.baz = 1`）逐段下钻到子消息字段。
4. 聚合值 `{ a: 1 b: [2, 3] c { d: "x" } }` 用 text format 子集解析：标量、枚举名、嵌套消息、列表、`[ext.name]` 扩展键、`Any` 的展开形式 `[type.googleapis.com/x.Y] { ... }`。
5. 解释后的结果按 `*Options` 消息结构存成 map（与 gpb 解码 descriptor 的形状相同）；自定义选项（扩展）编码成线上字节留在 `` 里，与 protoc 输出的 descriptor 一致。找不到的选项报错（protoc 也报错，`uninterpreted_option` 只出现在 `allow_unknown` 模式）。
6. 实现照 protoc 的做法：每条选项先编码成一个线上字段按源码顺序追加，最后把整串字节按 descriptor.proto 解码。protoc 二进制里内嵌了几份带扩展的 .proto（`cpp_features`、`java_features` 等），这些扩展会被 protoc 认出、合并成规范编码并排在前面；`bpc_options` 照样处理，所以 descriptor 与 protoc 逐字节相同。

`default` 和 `json_name` 是伪选项：存进 FieldDescriptorProto 的 `default_value` / `json_name`，不进 options。

**选项保留策略（retention）**：`RETENTION_SOURCE` 的选项在生成的运行时 descriptor 里要剥掉（protoc 对 runtime descriptor 也这么做）；对拍时用 protoc 的 `--retain_options` 产出完整版本来比。

### 5.4 特性解析（bpc_features）

**缺省值表**：不手写，由编译器读 `descriptor.proto` 里 `FeatureSet` 每个字段的 `edition_defaults` 和 `feature_support` 现场算出 FeatureSetDefaults，自定义特性（扩展 `FeatureSet` 的消息）也走同一套机制。这样 protobuf 上游增加特性时，只需要更新内置的 descriptor.proto。

**proto2 / proto3 换算成等价特性**（按 editions 文档里的 legacy 映射）：

| 源写法 | 换算 |
|---|---|
| 文件 `syntax = "proto2"` | edition = `EDITION_PROTO2` 的缺省值（EXPLICIT、CLOSED、EXPANDED、NONE、LENGTH_PREFIXED、LEGACY_BEST_EFFORT） |
| 文件 `syntax = "proto3"` | edition = `EDITION_PROTO3` 的缺省值（IMPLICIT、OPEN、PACKED、VERIFY、ALLOW） |
| proto2 `required` | 字段 `field_presence = LEGACY_REQUIRED` |
| proto2 `group` | 字段 `message_encoding = DELIMITED` |
| `[packed = true/false]`（proto2 / proto3） | 字段 `repeated_field_encoding = PACKED/EXPANDED` |
| proto3 `optional` | 字段 `field_presence = EXPLICIT`，并合成 oneof（`proto3_optional = true`） |

**继承链**：

```
file
 ├─ message ─┬─ field
 │           ├─ oneof ── field（oneof 里的字段从 oneof 继承）
 │           ├─ nested message / enum（递归）
 │           └─ extension（从定义它的作用域继承，不从 extendee 继承）
 ├─ enum ── enum value
 ├─ extension（顶层）
 └─ service ── method
```

每一级 = 父级 resolved 值 ⊕ 本级显式写的 `features`。合并规则和 protobuf 的 MergeFrom 一致：本级写了的字段覆盖父级，子消息逐字段合并。

**校验**（解析阶段）：
- 特性的 `targets` 必须包含当前元素类型。
- `edition_introduced` 晚于文件 edition，或 `edition_removed` 不晚于文件 edition 时报错；`edition_deprecated` 报警告。
- `field_presence` 不能写在 repeated、oneof 成员、extension 字段上。
- `IMPLICIT` 不能配 `default`；`IMPLICIT` 字段不能是 message 类型。
- `LEGACY_REQUIRED` 只能写在 2023 及以后的文件里。
- `DELIMITED` 只对 message 字段有效，map 值另有规则。
- `enum_type = CLOSED` 的枚举不能用在 `IMPLICIT` 字段上。
- 2026 才有的特性（`enforce_proto_limits`、`STYLE2026`、`STRICT`）按 descriptor.proto 的 `edition_introduced` 检查：低于 2026 的文件里写了报错。

**派生出的帮助属性**（写进 IR，供代码生成使用；与 implementation.md 里的 helper 一一对应）：
- `has_presence`：repeated 为 false；message、extension、oneof 字段为 true；其余字段在 `field_presence =/= IMPLICIT` 时为 true。
- `is_required`
- `is_packed`：repeated 字段，标量数值类型，且 `repeated_field_encoding = PACKED`。
- `requires_utf8_validation`：string 类型，且 `utf8_validation = VERIFY`。map 的 key 和 value 也按此规则判断。
- `is_delimited`：message 字段，且 `message_encoding = DELIMITED`，map 字段除外。
- `enum_closed`
- `json_format`

## 6. 语义校验（bpc_validate）

不按规则分类，而是**照 protoc 的代码结构与顺序**实现，因为诊断要逐行一致（先后、位置、措辞）。
规则分散在几个阶段里（每个阶段只在前面没有错误时才做）：

1. build（`bpc_build`）：重名、字段号范围 / 19000–19999、保留号与保留名、扩展范围重叠、
   枚举值的 C++ 作用域提示、嵌套深度上限 32；出错时给顶层消息附 "Suggested field numbers"。
2. cross-link（`bpc_link`）：类型 / extendee 查找（含 "not imported"、"resolved to … innermost
   scope"）、2024 可见性、default 与类型匹配、文件内字段号 / 扩展号查重（按消息实例）、
   跨文件扩展号冲突警告。
3. 选项与特性（`bpc_options`、`bpc_features`）。
4. `bpc_validate:options/3` = protoc `ValidateOptions`，按 protoc 访问顺序（文件；消息 → 枚举（含值）
   → oneof → 字段 → 嵌套消息 → 扩展 → 扩展范围；文件级枚举、扩展、服务（含方法））：
   - 文件：editions 下的文件级限制、lite import、proto3 规则（扩展只能用于选项、required、
     default、closed 枚举、group、扩展范围、MessageSet）；
   - 消息：JSON 名唯一性（缺省名一轮、自定义名一轮；`LEGACY_BEST_EFFORT` 降为警告）、
     扩展范围上限与 extension declaration；
   - 字段：feature_support、editions 字段特性限制、ctype（2024+）、lazy、packed、MessageSet、
     lite 扩展、map entry 误用 / key 类型 / 枚举首值、jstype、json_name、extension declaration 匹配；
   - 枚举：值名去前缀后冲突、自定义 JSON 字符串冲突、open 枚举首值为 0、`allow_alias`；
   - 枚举值：feature_support、自定义 JSON 字符串；服务：lite 文件的 generic services。
5. 已有错误时：`map_conflicts/3`（map entry 与同名嵌套类型 / 字段 / 枚举 / oneof）。
6. 无错误时依次：未使用 import 警告、生命周期（只对根文件报）、`naming/3`
   （`enforce_naming_style` STYLE2024 / STYLE2026）、`limits/3`（`enforce_proto_limits`）、
   `visibility/3`（STRICT 下嵌套类型不能 `export`）。

protoc 只记录部分位置（legacy location）；没有记录的报成 `file: msg`（不带行列），例如 oneof、
合成的 map entry、扩展范围的选项。负面用例与规则对照见 `apps/beamai_protoc/test/neg/RULES.md`。

## 7. IR（bpc_ir）

IR 是对 descriptor 的直接映射：

`bpc_front:compile/2` 的结果：

```erlang
#{order := [FileName],                       % 依赖在前
  irs := #{FileName => FileDescriptorProtoMap},
  resolved := #{FileName => #{file | FullName => #{features := Features,
                                                   has_presence, is_packed, ...}}},
  locs := #{FileName => bpc_locs:locs()}}
```

FileDescriptorProtoMap 的形状与 gpb（maps + strings_as_binaries + preserve_unknown_fields）解码 descriptor.proto 得到的完全相同：未设置的 optional 字段不出现，repeated 字段总是出现。

- 字段名用原子，全部按 descriptor.proto 的 snake_case 命名。值和 protoc 输出的 descriptor 完全对应：类型名带前导点，`label` / `type` 用枚举原子（`'TYPE_INT32'`）。
- map 展开成 `XxxEntry` 消息（`options.map_entry = true`），group 展开成嵌套消息加 `TYPE_GROUP`。editions 里 DELIMITED 的消息字段在 descriptor 里仍是 `TYPE_MESSAGE`（protoc 输出的也是），编码方式看 resolved 里的 `is_delimited`。
- proto3 optional 合成的 oneof 名是 `_<field>`，冲突时前面加 `X`，规则与 protoc 一致。
- IR 可以直接用 `google_protobuf_descriptor_pb:encode_msg/2` 编成 `FileDescriptorProto` 二进制：
  - 用于 reflection 和 `Any` 解析；
  - 对拍时与 `protoc --descriptor_set_out --retain_options`（不带 `--include_source_info`）的输出用 gpb 解码后整体比较（`=:=`），自定义选项的字节也要相同。

## 8. 代码生成（bpc_gen_*）

### 8.1 输出形态

- 每个 `.proto` 生成一个模块，名字是 `<文件基名>_pb`，例如 `helloworld.proto` → `helloworld_pb`。
  - 选项 `{module_name_prefix, P}` / `{module_name_suffix, S}` 可以改前后缀。
  - 选项 `{module_name, by_package}` 改用包名生成：`foo.bar` → `foo_bar_pb`。
  - 不同目录下的同名文件冲突时，编译器报错，并提示用 `by_package`。
- 同时生成一个 `.hrl`，只包含 `-type` 和枚举宏；`records` 时另带 record 定义，
  `native_records` 时用 `-import_record` 引用 `.erl` 里的 native record 定义。
- 代码用 `erl_syntax` 构造，`erl_prettypr` 打印成可读的 `.erl`。生成的代码不用 parse transform，dialyzer 可以直接分析，每个函数都有 `-spec`。

### 8.2 消息表示（缺省 maps，可选 records / native records）

| protobuf | Erlang |
|---|---|
| int32/sint32/sfixed32/int64/... | `integer()` |
| float/double | `float() \| infinity \| '-infinity' \| nan` |
| bool | `boolean()` |
| string | `unicode:unicode_binary()`（用 binary，不用 list） |
| bytes | `binary()` |
| enum | 已知值用原子（`'FOO_BAR'`）；open 枚举的未知值用 `integer()` |
| message | `map()`（不带类型标签） |
| repeated | `list()` |
| map<K,V> | `#{K => V}` |
| oneof | 以 oneof 名为键，值为 `{FieldName, Value}`；可选 `{oneof, flat}` 改成平铺 |
| 显式存在性字段（未设置） | map 里没有这个键 |
| 隐式存在性字段（未设置） | 编码时等同零值；解码时总是填零值 |
| 未知字段 | 键 `'$unknown'`，值为原始字节 `binary()`；选项 `preserve_unknown` 缺省为 true |
| 扩展 | 键 `'$extensions'`，值为 `#{FieldNumber => Value}`，由扩展注册表编解码（见运行时设计） |

`{msg_format, records | native_records}` 只改变公共 API 的消息表示：record 定义在公共 API
边界转换（`'$to_map'/2` / `'$from_map'/2`），内部 `'$encode' / '$decode' / '$merge' / '$verify'`
和 JSON 运行时继续用 map（`bpb_json` 拿到 `decode_msg` 返回的 record 时先用 `'$to_map'/2` 转回 map）。
跨模块消息字段假定对端使用相同的 `msg_format`；自举模块（`bpc_gen_erl:bootstrapped_modules/0`，由
自举文件表算出）固定用 map。record 字段：显式存在性未设置为 `undefined`，隐式存在性为零值，
repeated 为 `[]`，map 为 `#{}`，另有 `'$unknown' = <<>>`（有扩展范围时再加 `'$extensions' = #{}`）；
转成 map 时 `undefined`、空的 `'$unknown'` / `'$extensions'` 不出现。`'$to_map'/2` 是宽松的：类型不对的
值原样留下，由 map 版的 `'$encode'` / `'$verify'` 报错（`verify_msg` 照样返回带路径的 `{error, ...}`）。
record 一律用 `#Name{...}` 模式匹配，不用 `element/2`。
`native_records` 是 Erlang 实验语法（`-record #Name{}`、`-export_record` / `-import_record`）：
OTP 28 的解析器不认识 `-record #Name{}`，这些 form 按 token 拼回文本（token 间补空格）放在 `-module`
之后；整个功能是实验性的，还没有在实现了 EEP 79 的 OTP 上编译验证过。

字段名原子用 `.proto` 原名，不做大小写转换。

### 8.3 生成模块的 API

```erlang
%% 消息
encode_msg(Msg, MsgName) -> iodata().          % MsgName :: 'pkg.Message'
encode_msg(Msg, MsgName, Opts) -> iodata().    % Opts: deterministic（map 按 key 排序）
decode_msg(Bin, MsgName) -> map() 或 record().
decode_msg(Bin, MsgName, Opts) -> map() 或 record(). % Opts: max_depth、discard_unknown
merge_msgs(A, B, MsgName) -> map() 或 record().
verify_msg(Msg, MsgName) -> ok | {error, {Path, Reason}}.   % Path 为字段路径
to_json(Msg, MsgName [, Opts]) -> json:encode_value().   % 转调 bpb_json，规则见运行时设计 §5
from_json(Term, MsgName [, Opts]) -> map() 或 record().  % 字段元数据由内部导出的 '$json'/1 提供

%% 内省
file_name() -> <<"helloworld.proto">>.
package() -> <<"helloworld">>.
message_names() -> ['helloworld.HelloRequest', ...].
enum_names() / enum_symbol(Enum, Int) / enum_value(Enum, Atom).
descriptor() -> binary().                      % 序列化的 FileDescriptorProto（运行时保留级）
dependencies() -> [Module].                    % 依赖 .proto 对应的模块
services() -> [ServiceDef].
service(<<"helloworld.Greeter">>) -> ServiceDef.

ServiceDef :: #{name := <<"helloworld.Greeter">>,
                methods := [#{name := <<"SayHello">>,
                              erlang_name := say_hello,
                              path := <<"/helloworld.Greeter/SayHello">>,
                              input := 'helloworld.HelloRequest',
                              output := 'helloworld.HelloReply',
                              input_stream := boolean(),
                              output_stream := boolean(),
                              idempotency := 'IDEMPOTENCY_UNKNOWN' | ...,
                              options := map()}]}
```

- 消息名用全限定名原子（`'pkg.Msg'`）。这些原子都是编译期已知的，不会泄漏。
- 生成模块的 `on_load` 不做事。类型注册由 beamai_protobuf 在首次按名查找时惰性完成（见运行时设计），这样避免 `on_load` 的各种坑。

### 8.4 编码 / 解码代码的形态

- **编码**：每个消息一个 `e_<id>/2` 函数，按字段号升序输出 iolist（oneof 成员在各自字段号的位置，扩展在扩展范围的位置，与 C++ 相同）。
  - 显式存在性的字段：map 里有键才写。
  - 隐式存在性的字段：值不等于零值才写；浮点 `-0.0` 要写。
  - packed 字段：先编成二进制，再加长度前缀。
  - DELIMITED 字段：START_GROUP + 内容 + END_GROUP。
  - 未知字段原样附在末尾。
- **解码**：每个消息一个二进制匹配循环 `d_<id>(Bin, Acc, Depth, Opts, End)`，返回 `{Msg, Rest}`；`End` 为 `none`（长度前缀）或 END_GROUP 的 tag（group / DELIMITED）。
  - 字段号和 wire type 合成的 tag 按规范编码写进函数头匹配；过长的非规范 tag 规范化后重新进入。
  - 同一个字段既接受 packed，也接受 expanded（规范要求）。
  - 已知字段号但 wire type 对不上（例如 DELIMITED 字段收到长度前缀）时，按未知字段处理，与 C++ / upb 一致，以 conformance 结果为准。
  - closed 枚举遇到未知值时，把整个字段原样放进 `'$unknown'`（gpb 没做）。
  - `requires_utf8_validation` 为真时做 UTF-8 校验，失败抛 `{invalid_utf8, Field}`。
  - 嵌套深度上限缺省 100。
  - 重复出现的 singular message 字段做合并；重复出现的 singular 标量取最后一个。
  - 累加器初值 `i_<id>()` 已经放好不需要记录存在性的字段（隐式存在性的零值、repeated 的 `[]`、map 的 `#{}`），
    这些字段读到时用 `A#{K := V}` 更新，map 形状始终不变，收尾不用 `maps:merge`；显式存在性字段读到才加键。
  - 短值在函数头里直接匹配，不经返回元组的帮助函数：1～2 字节的 varint、定长整数、浮点（NaN / 无穷大匹配不上
    float 段，落到通用子句）、长度前缀 1～2 字节的 bytes / string / 子消息 / map entry；map entry 函数同样按 tag
    匹配函数头。通用子句的 `'$dv'` 展开到 10 字节，packed 循环的 varint 展开到 2 字节。
  - `i_<id>/0`、`'$depth'/2`、`'$fin_unk'/1`、`'$rev'/1` 用 `-compile({inline, ...})` 内联。
- 热路径不调用运行时模块：varint、zigzag、packed 循环等帮助函数（`bpc_gen_helpers`）按用到的名字附带进每个生成模块。冷路径（JSON、扩展、`Any`）调用 beamai_protobuf。
- 合并 `m_<id>`、校验 `v_<id>`、收尾 `f_<id>`（repeated 反转、隐式存在性补零值、map 补空 map、required 检查）；对外之外还导出 `/3`、`/5`、`/3`、`/3`（以及有扩展时的 `/3`、`/4`）供跨模块调用。
- 基准见 [bench-protobuf.md](bench-protobuf.md)。

### 8.5 自举

- `beamai_protobuf` 里提交两样生成好的代码：
  - `google_protobuf_descriptor_pb.erl`：编译器自己需要；
  - WKT 模块（any/duration/timestamp/struct/wrappers/field_mask/empty/type/api/source_context）。
- 第一次生成时，编译器跳过 `descriptor()` 函数，因为那时还没有 descriptor 编码器。之后的生成都是完整版本。
- `scripts/bootstrap.sh` 重新生成这些文件，并与已提交的版本做 diff。CI 里不一致就失败。

## 9. 对外 API 与命令行

```erlang
beamai_protoc:compile_file(Path, Opts) -> {ok, [Output]} | {error, [Diag], [Diag]}.
beamai_protoc:compile_files([Path], Opts) -> ...   % 共享解析结果
beamai_protoc:parse(Path, Opts) -> {ok, Ir} | {error, ...}   % 只到 IR，供插件和反射使用
Opts:
  {include_paths, [Dir]}, {out_erl, Dir}, {out_hrl, Dir},
  {module_name_prefix, S}, {module_name_suffix, S}, {module_name, by_file | by_package},
  {oneof, tagged | flat}, {msg_format, maps | records | native_records},
  {preserve_unknown, boolean()}, {json, boolean()},
  {experimental_editions, boolean()}, {warnings_as_errors, boolean()},
  {descriptor_set_out, File}             % 与 protoc 同格式，主要用于对拍
Output :: #{proto := Path, erl := Path, hrl := Path, module := atom(), deps := [Path]}
```

- 命令行：`rebar3 escriptize` 构建出 escript `beamai_protoc`（`beamai_protoc_cli`），参数风格向 protoc 靠拢：`-I` / `--proto_path`、`--erl_out`、`--hrl_out`、`--grpc_out=server,client`、`--descriptor_set_out`、`--module_name_prefix` / `--module_name_suffix` / `--module_name`、`--oneof`、`--msg_format=maps|records|native_records`、`--no_json`、`--no_unknown`、`--experimental_editions`、`--fatal_warnings`。诊断按 protoc 格式写 stderr，有错退出码 1，参数错误 2。内置 .proto 随归档分发，启动时解到用户缓存目录。
- API 另有选项 `grpc`（生成桩，见 rebar3-plugin.md §5）、`code => false`（只写 descriptor）；输出里的 `imports` 是传递 import 的磁盘路径（插件做增量用）。
- protoc 插件：escript 同时是 `protoc-gen-beamai`。protoc 把请求写到 stdin，插件把响应写回 stdout；实现见
  `bpc_plugin`。protoc 调插件不带参数，所以插件模式要显式进入：按 protoc 惯例以 `protoc-gen-beamai`
  的名字运行（`rebar3 escriptize` 的 post_hook 建软链 `_build/default/bin/protoc-gen-beamai`），或设环境变量
  `BEAMAI_PROTOC_PLUGIN=1`，或只给一个参数 `--plugin`。不按 stdin 是不是管道猜：没有参数时照常报
  "Missing input file."（退出码 2）。

```sh
rebar3 escriptize
protoc -I proto --plugin=protoc-gen-beamai=_build/default/bin/protoc-gen-beamai \
  --beamai_out=grpc=both,no_json:src proto/helloworld.proto
```

- 请求里的 `FileDescriptorProto` 直接当 IR 用（`bpc_ir` 与 descriptor 形状相同）；不再走解析、链接、选项解释。
  FeatureSet 缺省值仍由 `bpc_features` 按内置 descriptor.proto 现场算，所以产物与直接编译保持一致。
- `--beamai_out=<插件参数>:<输出目录>`，参数用逗号分隔：`module_name_prefix` / `module_name_suffix` /
  `module_name`、`oneof`、`msg_format`、`grpc=server|client|both`（`grpc=server,client` 也行：紧跟 grpc 的
  裸 `server` / `client` 并进 grpc）、`no_json`、`no_unknown`。
- 响应总带 `supported_features = FEATURE_PROTO3_OPTIONAL | FEATURE_SUPPORTS_EDITIONS`、
  `minimum_edition = EDITION_PROTO2`、`maximum_edition = EDITION_2026`（与直接编译的支持窗口一致）；
  不声明的话 protoc 直接拒绝含 proto3 optional 的文件和所有 editions 文件。用户错误（未知参数等）放进
  `error` 字段。
- 限制：editions 的自定义 FeatureSet 扩展不解析。真实 protoc 验收：`scripts/check-plugin.sh`。

## 10. 风险与未决

| 项 | 说明 |
|---|---|
| protoc 作用域、JSON 名冲突等边角行为 | 以对拍结果为准，不以文档为准 |
| conformance runner 要编 C++ | 放 docker 里构建，只在测试档使用 |
| 生成代码体积 | 大 proto（unittest_enormous_descriptor）要控制生成时间和 beam 大小，M4 要做基准 |
| Edition 2026 | 已随 protoc 36.x 发布；语法无变化，差别在特性缺省值（`STYLE2026`、`PROTO_LIMITS2026`、`STRICT`）和对应校验，见 protocolbuffers.github.io news/2026-07-13 与 editions/features |
