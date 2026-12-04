# beamai_protobuf：protobuf 运行时设计

状态：草案（2026-12-02）
上级：[00-overview.md](00-overview.md)，代码生成见 [protoc.md](protoc.md) §8

## 1. 定位

生成的代码只依赖这个 app，且只在冷路径上调用它。热路径（各消息的编解码）由生成的代码自己内联完成。本 app 不依赖任何第三方库。

## 2. 模块

| 模块 | 内容 |
|---|---|
| `beamai_protobuf` | 门面：`encode/2`、`decode/2`、`to_json/2`、`from_json/2`、`to_text/2`、`from_text/2`，按全限定名找到模块后转调 |
| `bpb_wire` | wire 原语：varint 编解码、zigzag、fixed32/64、float/double（含 inf/nan/-0.0）、tag、长度前缀、跳过一个字段（含嵌套 group）、packed 解码 |
| `bpb_utf8` | UTF-8 校验，基于 `unicode:characters_to_binary/3` 判断结果是否 `incomplete` / `error` |
| `bpb_registry` | 类型注册表：消息 / 枚举全限定名 → 模块，`persistent_term` 存储；惰性加载 |
| `bpb_ext` | 扩展注册表 + `'$extensions'` 的编解码 |
| `bpb_unknown` | 未知字段工具：逐字段遍历、按字段号取出、丢弃 |
| `bpb_json` | JSON 映射运行时：标量规则、WKT 特殊格式、`Any` |
| `bpb_text` | 文本格式运行时：输出、词法与解析（§6） |
| `bpb_wkt` | WKT 帮助函数：Timestamp ↔ `calendar` / 系统时间、Duration ↔ 毫秒 / 纳秒、Struct ↔ Erlang 项、FieldMask 路径 |
| `bpb_descriptor` | 读取各生成模块的 `descriptor/0`，组装 FileDescriptorSet，按符号名 / 文件名 / 扩展号查找（reflection 服务直接用它） |
| `google_protobuf_*_pb` | 自举生成的 descriptor 与 WKT 模块（提交进仓） |

`priv/proto/` 放随包分发的 .proto：`google/protobuf/*.proto`（WKT + descriptor.proto）、`google/rpc/{status,code,error_details}.proto`，供编译器作为内置 include 路径。

## 3. 类型注册表

- 首次调用 `bpb_registry:lookup('pkg.Msg')` 时，若表中没有，就扫描 `code:all_available()` 里以 `_pb` 结尾、导出 `message_names/0` 的模块，建立全量索引并写入 `persistent_term`。这一步代价高，但只做一次。
- 生成模块也可以显式登记：`bpb_registry:register(Module)`。gRPC server 启动时会对注册服务用到的模块调用它，避免全量扫描。
- 热升级或新加载模块后，可调 `bpb_registry:refresh/0`。
- 用途：`Any` 的打包和解包、JSON 中的 `Any`、扩展、reflection。

## 4. 扩展

- 生成模块导出 `extensions() -> [#{extendee := 'pkg.Msg', number := N, name := 'pkg.ext', module := Mod, repeated := boolean()}]`；值的编解码由定义扩展的模块的 `'$encode_ext'/3`、`'$decode_ext'/4` 完成（每个扩展生成一个只含该字段的合成消息）。
- `'$extensions'` 是 `#{N => {raw, Bin} | Value}`：解码时先按字段号收集原始字节；用户调用 `bpb_ext:get(Msg, ExtName)` 时，再按注册表定义惰性解码。`bpb_ext:set/3` 写入已解码的值。编码时两种形式都接受。
- 这样不需要在解码时就知道全部扩展，与 Java / C++ 的 ExtensionRegistry 语义相近。

## 5. JSON 映射

按 `programming-guides/json.md` 实现：
- 字段名：输出用 lowerCamelCase 或 `json_name`；输入时原名、驼峰都接受。
- int64 系列输出为字符串，输入时数字和字符串都接受。
- 浮点 `NaN` / `Infinity` / `-Infinity` 写成字符串。
- bytes 用标准 base64 输出，输入时也接受 URL-safe 写法。
- 枚举输出为名字；open 枚举的未知值输出为数字。
- 选项：`emit_defaults`（输出隐式存在性字段的零值）、`use_proto_names`、`enum_as_int`、`ignore_unknown`（解析时忽略未知字段）。
- WKT 特殊格式：Timestamp 用 RFC 3339（`Z`，纳秒精度为 0/3/6/9 位）；Duration 写成 `"1.5s"`；Struct、Value、ListValue 映射为原生 JSON；Wrappers 输出为裸值；FieldMask 写成逗号分隔的驼峰路径；Empty 写成 `{}`；Any 写成 `{"@type": ..., ...}`，WKT 时值放在 `"value"` 里。
- 底层用 stdlib `json`。为了区分 null 与缺失，解码用 `json:decode/3` 的自定义回调，null 取 `null` 原子；对象键重复报错。
- 字段值为 `null` 等于没设置；例外是 `google.protobuf.Value`（null 值）和 `NullValue` 枚举。
- 扩展的键写成 `"[pkg.ext]"`，按注册表里的扩展定义编解码。
- Any：JSON 形式不是普通对象的 WKT（Timestamp、Duration、FieldMask、Struct、Value、ListValue、Wrappers、Any）放在 `"value"` 里；Empty 与普通消息一样字段内联（与 C++ 一致）。
- 实现形态：生成模块只导出 `to_json` / `from_json` 和字段元数据 `'$json'/1`，规则都在 `bpb_json`；`from_json` 经二进制往返一次，结果与 `decode_msg` 同形。错误抛 `{protobuf_json, Reason, Context}`。

## 6. 文本格式

按 Text Format Language Specification 实现，以 conformance 的 text format 套件为准（909 个用例全过）：
- 生成模块导出 `to_text/2,3`、`from_text/2,3`，与 JSON 共用字段元数据 `'$json'/1`：group 式字段（proto2 group，
  或 editions 里 DELIMITED 且类型名小写等于字段名、与字段同文件同作用域的字段）多一个 `text`（类型短名），
  消息有保留字段名时多一个 `reserved`。编译选项 `{json, false}` 时同样不生成。
- 输出：字段按字段号，每个一行、缩进两格（`single_line` 时一行）；group 式字段用类型名；map 按键排序，
  每个条目写成 `name { key: .. value: .. }`；扩展写成 `[pkg.ext]`，排在普通字段之后；字符串可打印 ASCII 原样，
  其余字节写八进制转义；浮点用最短往返表示，特殊值写 `inf` / `-inf` / `nan`；Any 按普通消息输出
  （`type_url` / `value`）。`print_unknown` 时未知字段按字段号输出，长度前缀的值能完整解析成字段时按嵌套消息输出
  （与 C++ 相同），fixed32/64 写十六进制。
- 解析：字段名用原名，group 式字段也接受类型名；消息值前冒号可省，`{}` 与 `<>` 都行；repeated 可多次出现或
  写列表；字段后可有一个 `,` / `;`；`#` 注释；`[pkg.ext]` 扩展与 Any 展开（`[前缀/类型全名] { ... }`，前缀按
  RFC 3986 路径字符检查，`%` 后要两位十六进制），方括号里允许空白与注释；保留字段名的值不论形状都跳过。
- 数值：整数接受十进制 / 十六进制 / 八进制，按类型检查范围，unsigned 不接受负号；浮点接受十进制整数与浮点字面量、
  `f` 后缀、`inf` / `infinity` / `nan`（不分大小写），不接受十六进制 / 八进制；指数极大时直接得到无穷大或（带符号的）
  零，float 字段按 float32 舍入（溢出为无穷大）。枚举接受名字或数字，closed 枚举的未知数字报错。
- 字符串：相邻字面量拼接；转义 `\a \b \f \n \r \t \v \\ \' \" \?`、八进制 1～3 位、`\x` 1～2 位、`\u` 4 位、`\U` 8 位
  （代理项、超出 U+10FFFF 报错）；字面量里不能有换行；string 字段要求合法 UTF-8。
- 非 repeated 字段出现两次、一个 oneof 出现两个成员、未知字段名 / 扩展、Any 的类型找不到都报错。
  不支持按字段号写字段（C++ 的 `AllowFieldNumber`）。
- `from_text` 与 `from_json` 一样经二进制往返一次，结果与 `decode_msg` 同形。错误抛 `{protobuf_text, Reason, Context}`。

## 7. 限制与错误

- 解码错误统一抛 `error({protobuf_decode, Reason, Context})`。Reason 包括 `truncated`、`varint_too_long`、`invalid_wire_type`、`invalid_utf8`、`max_depth`、`missing_required`。门面 `beamai_protobuf:decode/2` 把它转成 `{error, ...}`。
- 消息大小：单条不超过 2 GiB。gRPC 层另有自己的上限，见 [grpc-common.md](grpc-common.md)。
- required 字段：解码后检查，可以用选项关掉（`check_required => false`）。conformance 里有 proto2 required 的用例。

## 8. 测试

- `bpb_wire`：PropEr 往返测试；边界值包括 varint 10 字节、负 int32 编成 10 字节、fixed 浮点特殊值。
- 与 gpb 对拍：同一个 .proto 由 gpb（test 依赖）和本仓分别生成代码，用随机消息互相编解码，结果必须相同。只比较 proto2/proto3 语义，gpb 不支持的项跳过。
- 文本格式：`bpc_gpb_SUITE` 的 `text_roundtrip`（随机消息 to_text / from_text 往返，多行与单行）、`bpc_text_SUITE`。
- conformance：见 tasks/M5-json-conformance.md；text format 套件的失败清单是 `test/conformance/text_format_failure_list.txt`（空）。runner 通过 stdin/stdout 与 `test/conformance/beamai_conformance` escript 交互（实现 `conformance.proto` 的 ConformanceRequest/Response 协议）。
