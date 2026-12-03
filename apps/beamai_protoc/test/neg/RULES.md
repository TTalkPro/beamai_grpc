# protoc semantic checks (DescriptorBuilder & friends) — catalogue

Sources: `~/.cache/beamai_grpc-refs/protobuf/src/google/protobuf/` (pinned main, Nov 2026):
`descriptor.cc` (line numbers below refer to it), `feature_resolver.cc`, `symbol_checker.cc`,
`symbol.cc`, `naming_style.cc`, `descriptor_builder.h`, `compiler/importer.cc`, `compiler/parser.cc`.
Goldens were produced with the **protoc 36.2 binary**, which is *older than the source tree*; where the
two disagree the binary wins and the entry says so (see "Binary vs source" at the end).

Case files: `cases/NNN-*.case` (regenerate with `./gen.sh [case...]`). Numbering has gaps where a
draft case turned out to be pre-empted by the parser and was dropped.

## 0. Preamble — how protoc drives the builder

### 0.1 Pool configuration used by protoc (`compiler/command_line_interface.cc:1632-1655`)

`DescriptorPool(source_tree_database, ValidationErrorCollector)` — i.e. **with a fallback database**,
plus `EnforceWeakDependencies(true)`, `EnforceSymbolVisibility(true)`, `EnforceNamingStyle(true)`,
`EnforceProtoLimits(true)`, `EnforceFeatureSupportValidation(true)`, and in compile mode
`EnforceExtensionDeclarations(kCustomExtensions)` (declarations enforced for every extendee except
those in `google/protobuf/descriptor.proto`, `descriptor.cc:4373`). Every input file is registered with
`AddDirectInputFile(name)` (is_error = false) → unused imports are *warnings*. `enforce_dependencies_`
is on (default), `allow_unknown_` and `lazily_build_dependencies_` are off,
`deprecated_legacy_json_field_conflicts_` is off.

Consequences: `AddImportError` always uses the "was not found or had errors" wording (fallback db
present; the "has not been loaded" variant is unreachable). Dependencies are built eagerly from the
fallback db *before* the importing file (`BuildFile`, 5554-5574), so a dependency's errors are printed
first and the importer then gets `Import "x" was not found or had errors.` (case 018).

### 0.2 Phase order inside `BuildFile` / `BuildFileImpl` (5490-6016)

1. **BuildFile pre-checks** (5502-5540): recursion check against the pending-file stack
   (`AddRecursiveImportError`, returns immediately), package-name length (> 511 → return).
2. Eager dependency loading via fallback db (5554-5574). Then `FinalizePlanning` ("The file is too large.").
3. **BuildFileImpl header** (5601-5684): syntax/edition → `FeatureResolver::Create` (errors via
   MaybeAddError, EDITIONS); missing name; `AddFile` (duplicate file → return); package depth
   (return); `AddPackage`.
4. **Imports** (5712-5857): null char (return), listed-twice, missing → `AddImportError`;
   option-imports that are missing become placeholders and are reported later (step 8);
   public/weak index sanity.
5. **Build (symbol add)** (5860-5866): `BUILD_ARRAY` over messages, enums, services, extensions, then
   file options are copied. `BuildMessage`/`BuildEnum`/`BuildField…`/`BuildEnumValue`/`BuildService`/
   `BuildMethod`/`BuildOneof`/`BuildExtensionRange`/`BuildReservedRange` run here; each calls
   `AddSymbol` (and `ValidateSymbolName`). All build-phase errors are collected; nothing stops early
   except per-function `return`s.
6. **Cross-link** `CrossLinkFile` (5871): messages (recursively, nested first), file extensions,
   services. Runs **even if the build phase had errors**.
7. **SuggestFieldNumbers** (5873) if any number-related hint was requested during build. Runs even with
   errors (in fact it only exists to annotate errors).
8. Missing option-import report (5877-5885): only if there are uninterpreted options to interpret.
9. **Gate 1** `if (!has_errors())` (5890): option interpretation (non-extension options), then
   **feature resolution** (`ResolveFeatures` over every descriptor, pre-order visit), then
   `PostProcessFieldFeatures`, then extension options are interpreted. ⇒ *If build or cross-link
   produced any error, options are never interpreted and features never resolved.*
10. **Gate 2** `if (!has_errors())` (5936): `ValidateOptions` over every descriptor (pre-order visit, see
    0.4). ⇒ any error from option interpretation / feature resolution suppresses all validation.
11. `if (has_errors())` (5945): `DetectMapConflicts` — runs **only when there are already errors**.
12. `if (!has_errors() && !unused_dependency_.empty())` (5955): `LogUnusedDependency`.
13. `if (!has_errors())` (5962): queue deferred feature-lifetime validation (proto_features_ and
    non-empty options of every descriptor).
14. `if (!has_errors() && enforce_naming_style_)` (5979): `ValidateNamingStyle` for descriptors whose
    resolved `enforce_naming_style` is ≥ STYLE2024 and ≠ STYLE_LEGACY (`descriptor_builder.h:513`).
15. `if (!has_errors() && enforce_proto_limits_)` (5988): `ValidateProtoLimits` for descriptors whose
    resolved `enforce_proto_limits` ≠ LEGACY_NO_EXPLICIT_LIMITS (i.e. edition 2026+ by default).
16. `if (!has_errors() && enforce_symbol_visibility_)` (5998): `SymbolChecker::CheckSymbolVisibilityRules`.
17. Return null if any error (tables rolled back).
18. **Deferred** (outside the builder, after the whole transaction, `WithBuildTransaction` 1823-1833 →
    `DeferredValidation::Validate` 1386-1425): `FeatureResolver::ValidateFeatureLifetimes` for every queued
    item; errors → RecordError(location NAME), warnings → RecordWarning only if the file is a direct input.
    Because step 13 is gated, lifetime checks never run for a file that already had errors.

So the effective "error tiers" are: {header, imports, build, cross-link, suggestions} → {options,
features} → {ValidateOptions} → {unused imports, naming, limits, visibility, lifetimes — each gated on
no error so far, *and each later step is skipped once an earlier one adds an error*}. Warnings do not
count as errors (`has_errors()` checks `error_count_`). Up to 1000 errors / 1000 warnings are kept
(`kMaxNumErrors`, descriptor_builder.h:93).

### 0.3 Locations and message format

`AddError(element_name, descriptor_proto, ErrorLocation, msg)` → `ValidationErrorCollector`
(importer.cc:270-300) looks up `(proto*, location)` in the parser's `SourceLocationTable`; IMPORT
looks up `(file proto, import name)` instead. If nothing was recorded the line is −1 and protoc prints
`file: msg` with **no line:col**. Otherwise `file:LINE:COL: msg` (1-based), warnings
`file:LINE:COL: warning: msg`. The parser records only these legacy locations (parser.cc
`RecordLegacyLocation`):

| proto | locations recorded |
|---|---|
| FileDescriptorProto | OTHER (start of file, 1:1), EDITIONS (the `syntax`/`edition` statement), NAME (the `package` statement), IMPORT per import name (also pseudo-names `"option"`/`"weak"`) |
| DescriptorProto | NAME |
| FieldDescriptorProto | TYPE (label/type start), NAME, NUMBER, DEFAULT_VALUE, OPTION_NAME + OPTION_VALUE (json_name only), EXTENDEE (**first field of an `extend` block only**, parser.cc:2129) |
| group field + its message | NAME |
| ExtensionRange / ReservedRange (msg & enum) | NUMBER |
| EnumDescriptorProto | NAME |
| EnumValueDescriptorProto | NAME, NUMBER |
| ServiceDescriptorProto | NAME |
| MethodDescriptorProto | NAME, INPUT_TYPE, OUTPUT_TYPE, OTHER (stream keywords) |
| UninterpretedOption | OPTION_NAME, OPTION_VALUE |
| OneofDescriptorProto, synthesized map-entry messages/fields | **nothing** |

Hence e.g. every oneof-targeted error, every error whose location kind is not in the table for that
proto (NUMBER on a message, EXTENDEE on an extension range, SYMBOL, OPTION_NAME on a non-json_name
field…) prints without a position.

### 0.4 Visit order

`VisitDescriptors` (descriptor_visitor.h) is pre-order: file; then each message (message itself, its
enums (+values), oneofs, fields, nested messages, extensions, extension ranges); then file enums, file
extensions, services (+methods). Errors from ValidateOptions / naming / limits come out in this order
(case 198: message, nested enum, enum value, *then* field).

### 0.5 Legend

Phase: **H** header/imports, **B** build (symbol add), **X** cross-link, **S** suggest-field-numbers,
**F** feature resolution (gate 1), **V** ValidateOptions (gate 2), **M** DetectMapConflicts (only
with prior errors), **U** unused imports, **N** naming style, **L** proto limits, **Y** symbol
visibility checker, **D** deferred lifetimes.
Reach: **yes** (case listed), **parser** (the parser rejects the input first — unreachable from
.proto), **no** (only for hand-built descriptors), **huge** (reachable but needs enormous input; no case).

---

## 1. Symbols and packages

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 1.1 | AddSymbol | `"$full_name" contains null character.` | full name contains `\0` | NAME | B | no |
| 1.2 | AddSymbol | `"$full_name" is already defined.` | symbol already in pool, defined in the same file, name has no `.` (global scope) | NAME | B | yes 002, 063 |
| 1.3 | AddSymbol | `"$last_component" is already defined in "$scope".` | same, name has a `.` | NAME | B | yes 001, 004, 062, 234-238 |
| 1.4 | AddSymbol | `"$full_name" is already defined in file "$other_file".` | symbol already defined by another file (incl. a package of another file colliding with a message) | NAME | B | yes 003, 006 |
| 1.5 | AddPackage | `"$name" contains null character.` | | NAME | H | no |
| 1.6 | AddPackage | `"$pkg_prefix" is already defined (as something other than a package) in file "$file".` | a package component (whole name or any dotted prefix) already exists as a non-package symbol | NAME (package stmt) | H | yes 005 |
| 1.7 | ValidateSymbolName | `Missing name.` | empty name/package component | NAME | B/H | parser |
| 1.8 | ValidateSymbolName | `"$name" is not a valid identifier.` | char outside `[A-Za-z0-9_]` | NAME | B/H | parser |
| 1.9 | AllocateNameStrings / BuildFieldOrExtension / BuildEnumValue | `Name too long.` | full name > uint16 max (entity-name allocation fails) | NAME | B | huge |
| 1.10 | BuildEnumValue | `Note that enum values use C++ scoping rules, meaning that enum values are siblings of their type, not children of it.  Therefore, "$name" must be unique within $outer, not just within "$enum".` ($outer = `"pkg"` / `"Msg.full"` / `the global scope`) | the value was unique inside its enum but its sibling-scope AddSymbol failed (always follows 1.2/1.3) | NAME | B | yes 062, 063 |

## 2. File header, imports

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 2.1 | AddRecursiveImportError | `File recursively imports itself: $f1 -> $f2 -> ... -> $file` | file found on the pending stack; reported on the file that closes the cycle (element = next file in stack, or itself). Followed by import errors up the chain | IMPORT | H | yes 015, 241 |
| 2.2 | BuildFile | `Package name is too long` | package length > 511 (NameLimits::kPackageName); returns | NAME | H | yes 019 |
| 2.3 | BuildFile | `The file is too large.` | flat allocation planning fails | OTHER | H | huge |
| 2.4 | BuildFileImpl | `Unrecognized syntax: $syntax` | syntax not "", proto2, proto3 | OTHER | H | parser |
| 2.5 | BuildFileImpl → FeatureResolver::Create | `Edition $e is earlier than the minimum supported edition $min` / `Edition $e is later than the maximum supported edition $max` / defaults-table errors (`Invalid edition $e specified.`, `Feature set defaults are not strictly increasing.  Edition $a is greater than or equal to edition $b.`, `No valid default found for edition $e`, ValidateMergedFeatures on defaults) | edition outside compiled defaults | EDITIONS | H | parser (parser rejects unknown editions, `Unknown edition "2027".`; UNSTABLE is rejected by the CLI first) |
| 2.6 | BuildFileImpl | `Missing field: FileDescriptorProto.name.` | | OTHER | H | no |
| 2.7 | BuildFileImpl | `"$name" contains null character.` (file name / import name) | | NAME / IMPORT | H | no |
| 2.8 | BuildFileImpl | `A file with this name is already in the pool.` | AddFile fails; returns | OTHER | H | no (not via a single protoc run) |
| 2.9 | BuildFileImpl | `Exceeds Maximum Package Depth` | number of `.` in package > kPackageLimit; returns. **Binary: > 100 dots; source main: > 64** | NAME | H | yes 020 |
| 2.10 | AddTwiceListedError | `Import "$name" was listed twice.` | same name twice in dependency+option_dependency list | IMPORT | H | yes 016 |
| 2.11 | AddImportError | `Import "$name" was not found or had errors.` (variant `... has not been loaded.` without fallback db) | dependency not in pool after eager loading (missing file — preceded by the importer's `$name: File not found.` — or the dependency failed to build) | IMPORT | H | yes 015, 017, 018 |
| 2.12 | BuildFileImpl → AddImportError | same text | a missing `import option` file, reported only if the file has options to interpret (after cross-link) | IMPORT | H | yes 242 (without options protoc 36.2 **crashes**, see notes) |
| 2.13 | BuildFileImpl | `Invalid public dependency index.` / `Invalid weak dependency index.` | index out of range | OTHER | H | no |
| 2.14 | ValidateOptions(file) | `Files that do not use optimize_for = LITE_RUNTIME cannot import files which do use this option.  This file is not lite, but it imports "$dep" which is.` | file not LITE_RUNTIME and some direct dependency is (first one only, then break) | IMPORT | V | yes 077 |
| 2.15 | ValidateOptions(file) | `option imports are not supported before edition 2024.` | edition < 2024 and option_dependency non-empty | IMPORT ("option") | V | parser (`option import is not supported before edition 2024.`) |
| 2.16 | ValidateOptions(file) | `weak imports are not allowed under edition 2024 and beyond.` | edition ≥ 2024 and weak deps | IMPORT ("weak") | V | parser (`weak import is not supported in edition 2024 and above. ...`) |
| 2.17 | FindSymbol (via AddNotDefinedError) | see 3.2 | a *type* found only through an `import option` file is not usable (option deps only satisfy lookups of fields/extensions) | TYPE | X | yes 244 |

## 3. Name resolution (CrossLinkField / CrossLinkMethod via AddNotDefinedError)

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 3.1 | AddNotDefinedError | `"$name" is not defined.` | lookup failed, no hints | TYPE / EXTENDEE / INPUT_TYPE / OUTPUT_TYPE | X | yes 007, 010, 011, 012, 236, 237 |
| 3.2 | AddNotDefinedError | `"$name" seems to be defined in "$file", which is not imported by "$this_file".  To use it here, please add the necessary import.` | the symbol exists in the pool but its file is not a (public-transitive) dependency (`possible_undeclared_dependency_`); `$name` is the candidate full name tried | same | X | yes 008, 244 |
| 3.3 | AddNotDefinedError | `"$name" is resolved to "$scope.$name", which is not defined. The innermost scope is searched first in name resolution. Consider using a leading '.'(i.e., ".$name") to start from the outermost scope.` | first component of a dotted name resolved to an aggregate in an inner scope but the rest is missing (`undefine_resolved_name_`); may be emitted together with 3.2 | same | X | yes 009 |

## 4. Message build checks

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 4.1 | BuildMessage | `Reached maximum recursion limit for nested messages.` | nesting depth reaches 32 (MaxMessageDeclarationNestingDepth); nested types are dropped (→ follow-up "not defined" errors) | OTHER (→ no position) | B | yes 029 (via groups; plain nested `message` hits the parser's own limit first) |
| 4.2 | BuildMessage | `Reserved name too long.` | a reserved name > 65535 chars | NAME | B | yes 246 |
| 4.3 | BuildMessage | `Reserved range $s2 to $e2 overlaps with already-defined range $s1 to $e1.` (ends inclusive = end-1) | two reserved ranges (half-open) intersect; reported on the earlier range, text names later range first | NUMBER | B | yes 021 |
| 4.4 | BuildMessage | `Field name "$n" is reserved multiple times.` | duplicate reserved name | NAME (msg) | B | yes 022 |
| 4.5 | BuildMessage | `$count fields in $msg exceeds the limit of 65535` | field_count > 65535 | TYPE | B | huge |
| 4.6 | BuildMessage | `Extension range $s to $e includes field "$name" ($num).` | field number inside an extension range (+ field-number hint) | NUMBER (range) | B | yes 023 |
| 4.7 | BuildMessage | `Field "$name" uses reserved number $num.` | field number in reserved range (+ hint) | NUMBER (range) | B | yes 024 |
| 4.8 | BuildMessage | `Field name "$name" is reserved.` | | NAME (field) | B | yes 025 |
| 4.9 | BuildMessage | `Extension range $s to $e overlaps with reserved range $rs to $re.` | | NUMBER | B | yes 026 |
| 4.10 | BuildMessage | `Extension range $s2 to $e2 overlaps with already-defined range $s1 to $e1.` | two extension ranges intersect | NUMBER | B | yes 027 |
| 4.11 | BuildExtensionRange | `Extension numbers must be positive integers.` | start ≤ 0 (+ hint) | NUMBER | B | yes 048 |
| 4.12 | BuildExtensionRange | `Extension range end number must be greater than start number.` | start ≥ end | NUMBER | B | yes 049 |
| 4.13 | BuildReservedRange(msg) | `Reserved numbers must be positive integers.` | start ≤ 0 (+ hint) | NUMBER | B | yes 050 |
| 4.14 | BuildReservedRange(msg) | `Reserved range end number must be greater than start number.` | start ≥ end | NUMBER | B | yes 051 |
| 4.15 | ValidateExtensionRangeOptions | `Extension numbers cannot be greater than $max.` ($max = 536870911, or 2147483647 with message_set_wire_format) | range end > max+1 (deferred from build so MessageSet can go beyond) | NUMBER on message (→ no position) | V | yes 150; control 151 |
| 4.16 | CheckFieldJsonNameUniqueness | `The custom JSON name of field "$f" ("$json") is invalid: JSON names may not start with '[' and end with ']'.` | custom json_name `[...]` | NAME | V | yes 037 |
| 4.17 | CheckFieldJsonNameUniqueness | `The $kind JSON name of field "$f" ("$json") conflicts with the $kind2 JSON name of field "$g"$suffix.` ($kind ∈ default/custom; $suffix = ` ("$other_json")` when the two differ — only possible by case) | two fields map to the same JSON name. Two passes (without / with custom names); pass 2 skips default-vs-default. **Warning** instead of error when message's resolved `json_format == LEGACY_BEST_EFFORT` (proto2 default; editions only if set) *and* at least one side is a default name. Skipped entirely if message option `deprecated_legacy_json_field_conflicts` | NAME (field) | V | yes 030-036 (031, 035 warnings), control 038 |

## 5. Field / extension build & cross-link

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 5.1 | BuildFieldOrExtension | `The [proto3_optional=true] option may only be set on proto3fields, not $full` (sic, no space) | proto3_optional set outside proto3 | TYPE | B | no |
| 5.2 | BuildFieldOrExtension | `The extension $full cannot be required.` | extension with LABEL_REQUIRED | TYPE | B | yes 039 (proto2) |
| 5.3 | BuildFieldOrExtension | `Repeated fields can't have default values.` | | DEFAULT_VALUE | B | yes 040 |
| 5.4 | BuildFieldOrExtension | `Boolean default must be true or false.` | | DEFAULT_VALUE | B | parser (`Expected "true" or "false".`) |
| 5.5 | BuildFieldOrExtension | `Invalid escaping in default value.` | bytes default fails CUnescape | DEFAULT_VALUE | B | parser/no |
| 5.6 | BuildFieldOrExtension | `Messages can't have default values.` | explicit type is message/group (groups only from .proto) | DEFAULT_VALUE | B | yes 042 |
| 5.7 | BuildFieldOrExtension | `Couldn't parse default value "$v".` | numeric default empty / trailing junk | DEFAULT_VALUE | B | parser (`Expected integer for field default value.`) |
| 5.8 | BuildFieldOrExtension | `Field numbers must be positive integers.` | number ≤ 0 (+ hint) | NUMBER | B | yes 044, 075, 076 (negative numbers: parser) |
| 5.9 | BuildFieldOrExtension | `Field numbers cannot be greater than 536870911.` | non-extension number > kMaxNumber (+ hint) | NUMBER | B | yes 045 |
| 5.10 | BuildFieldOrExtension | `FieldDescriptorProto.extendee not set for extension field.` / `FieldDescriptorProto.extendee set for non-extension field.` / `FieldDescriptorProto.oneof_index should not be set for extensions.` / `FieldDescriptorProto.oneof_index $i is out of range for type "$msg".` | malformed proto | EXTENDEE / TYPE | B | no |
| 5.11 | CrossLinkField | `"$extendee" is not a message type.` | extendee resolves to non-message | EXTENDEE | X | yes 064 |
| 5.12 | CrossLinkField | `Symbol "$full", defined in "$file" target of extend is not visible from "$this". $reason and cannot be accessed outside its own file` | extendee not visible (see 9.1) | EXTENDEE | X | yes 164 |
| 5.13 | CrossLinkField | `"$extendee" does not declare $num as an extension number.` | number not in any extension range of extendee | NUMBER | X | yes 065 |
| 5.14 | CrossLinkField | `Fields of oneofs must themselves have label LABEL_OPTIONAL.` | | NAME | X | no |
| 5.15 | CrossLinkField | `Symbol "$full", defined in "$file"  is not visible from "$this". $reason and cannot be accessed outside its own file` (note **two spaces** — empty usage string) | field type not visible (9.1) | TYPE | X | yes 161-163, 167, 250; control 251 |
| 5.16 | CrossLinkField | `"$type_name" is not a type.` | proto has no explicit type and the name resolves to a non-type (field, service, …). Scoped lookups skip non-types (LOOKUP_TYPES), so in practice needs a fully-qualified name | TYPE | X | yes 066, 067 |
| 5.17 | CrossLinkField | `"$type_name" is not a message type.` / `"$type_name" is not an enum type.` | explicit type set but symbol kind differs | TYPE | X | no (parser never sets type for named types; groups always resolve to their own message) |
| 5.18 | CrossLinkField | `Messages can't have default values.` | resolved message type with a default | DEFAULT_VALUE | X | yes 043 |
| 5.19 | CrossLinkField | `Default value for an enum field must be an identifier.` | enum default not an identifier token | DEFAULT_VALUE | X | yes 068 |
| 5.20 | CrossLinkField | `Enum type "$enum" has no value named "$v".` | default not a value of that enum (incl. a sibling enum's value) | DEFAULT_VALUE | X | yes 069, 070 |
| 5.21 | CrossLinkField | `Field with primitive type has type_name.` / `Field with message or enum type missing type_name.` | malformed | TYPE | X | no |
| 5.22 | CrossLinkField | `Extension number $n has already been used in "$extendee" by extension "$other".` | two extensions with same number in the **same file** | NUMBER | X | yes 073 |
| 5.23 | CrossLinkField | `Field number $n has already been used in "$msg" by field "$other". $hint.` ($hint = `Next available field number is $k` or `There are no available field numbers`) | duplicate field number. $k = first number not covered by the sorted set of (field numbers, ext ranges, reserved ranges) — the scan stops at the first range that doesn't contain the candidate, so a field numbered 0 makes it suggest 1 even if 1 is taken (076) | NUMBER | X | yes 071, 072, 076 |
| 5.24 | CrossLinkField | **warning** `Extension number $n has already been used in "$extendee" by extension "$other" defined in $file.` | pool-wide extension number clash with an extension from another file | NUMBER | X | yes 074 (exit 0) |
| 5.25 | SuggestFieldNumbers | `Suggested field numbers for $msg: $n1, $n2, $n3` | some number error requested a hint for a **top-level** message (nested messages are never visited — 075); up to min(3, #hints) free numbers skipping fields, extensions, reserved/extension ranges, 19000-19999 | location of the first hinted element | S | yes 023, 024, 044, 045, 048, 050, 076 |

## 6. Oneofs, map entries, cross-link structure

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 6.1 | CrossLinkMessage | `Fields in the same oneof must be defined consecutively. "$f" cannot be defined before the completion of the "$oneof" oneof definition.` | | TYPE | X | no |
| 6.2 | CrossLinkMessage | `Oneof must have at least one field.` | | NAME | X | parser (`oneof o {}` rejected) |
| 6.3 | CrossLinkMessage | `Messages with map_entry set must have at least 2 fields.` | map_entry && field_count < 2 (options not yet interpreted from .proto at this point) | NAME | X | no; **absent from 36.2 binary** |
| 6.4 | CrossLinkMessage | `Fields with proto3_optional set must be a member of a one-field oneof` | | OTHER | X | no |
| 6.5 | CrossLinkMessage | `Synthetic oneofs must be after all other oneofs` | | OTHER | X | no (parser appends synthetic oneofs last; control 087) |
| 6.6 | ValidateOptions(field) | `Groups cannot be map entries. Use a regular message field with map<KeyType, ValueType> syntax instead.` | TYPE_GROUP referencing a map_entry message | TYPE | V | parser (explicit `map_entry` rejected by parser) |
| 6.7 | ValidateOptions(field) | `$entry is a synthetic MapEntry message type, which is not allowed to be used as a field type.` + optional ` Maybe you meant ".$alt"?` | field is_map but not repeated, or entry name ≠ CamelCase(field)+"Entry", or different containing type; suggestion when a same-named message exists one scope out | TYPE | V | yes 100, 101 |
| 6.8 | ValidateOptions(field) | `map_entry should not be set explicitly. Use map<KeyType, ValueType> instead.` | ValidateMapEntry returned false (shape wrong) | TYPE | V | parser (same text from parser.cc:556) |
| 6.9 | ValidateMapEntry | `Key in map fields cannot be enum types.` | | TYPE | V | yes 102 |
| 6.10 | ValidateMapEntry | `Key in map fields cannot be float/double, bytes or message types.` | key float/double/message/group/bytes | TYPE | V | yes 103-105 |
| 6.11 | ValidateMapEntry | `Enum value in map must define 0 as the first value.` | map value enum whose first value ≠ 0 (closed enums) | TYPE | V | yes 106, 252 |
| 6.12 | DetectMapConflicts | `Expanded map entry type $E conflicts with an existing nested message type.` | **only when errors already exist**; duplicate nested name where one is a map entry (also two maps with same entry name) | NAME (msg) | M | yes 234, 238 |
| 6.13 | DetectMapConflicts | `Expanded map entry type $E conflicts with an existing field.` / `... existing enum type.` / `... existing oneof type.` | | NAME (msg) | M | yes 236, 235, 237 |

## 7. Enums

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 7.1 | BuildEnum | `Enums must contain at least one value.` | | NAME | B | yes 057 |
| 7.2 | BuildEnum | `Reserved name too long.` | | NAME | B | huge (same as 4.2) |
| 7.3 | BuildEnum | `Reserved range $s2 to $e2 overlaps with already-defined range $s1 to $e1.` (inclusive ends) | | NUMBER | B | yes 058 |
| 7.4 | BuildEnum | `Enum value "$n" is reserved multiple times.` | | NAME (enum) | B | yes 059 |
| 7.5 | BuildEnum | `Enum value "$n" uses reserved number $num.` | | NUMBER (range) | B | yes 060 |
| 7.6 | BuildEnum | `Enum value "$n" is reserved.` | | NAME (value) | B | yes 061 |
| 7.7 | BuildReservedRange(enum) | `Reserved range end number must be greater than start number.` | start > end (equal allowed) | NUMBER | B | yes 052 |
| 7.8 | CheckEnumValueUniqueness | `Enum name $v has the same name as $first if you ignore case and strip out the enum name prefix (if any). (If you are using allow_alias, please assign the same number to each enum value name.)` | after stripping the enum-name prefix and PascalCasing, two values with **different numbers** collide. **Warning** only if (`deprecated_legacy_json_field_conflicts` on the enum) and edition == PROTO2; otherwise error in every syntax | NAME (value) | V | yes 053, 054, 056; warning 055 |
| 7.9 | CheckEnumCustomStringUniqueness | `Alias values for number $n must have the same custom JSON string. "$v" has $cur but primary alias "$p" has $prim.` ($cur/$prim = `"str"` or `unset`) | allow_alias and aliases disagree on `(pb.enumvalue.json).string` | OPTION_VALUE (→ no position) | V | yes 230 (edition 2026) |
| 7.10 | CheckEnumCustomStringUniqueness | `$Kind JSON string "$s" conflicts with $kind2 JSON string of "$other".` ($Kind ∈ Default/Custom; $kind2 = default if other's name == s else custom) | JSON names (value names + custom strings) collide between values of different numbers | OPTION_VALUE | V | yes 227-229 |
| 7.11 | ValidateOptions(enum) | `The first enum value must be zero for open enums.` | resolved enum_type OPEN (proto3, editions default) and first value ≠ 0 | NUMBER (value 0) | V | yes 133, 134; control 135 |
| 7.12 | ValidateOptions(enum) | `"$v_full" uses the same enum value as "$first_full". If this is intended, set 'option allow_alias = true;' to the enum definition.` + ` The next available enum value is $k.` (omitted if $k ≥ INT32_MAX) | duplicate number without allow_alias=true | NUMBER | V | yes 136, 138 (allow_alias=false / useless allow_alias=true are rejected by the parser) |
| 7.13 | ValidateOptions(enum value) | FeatureResolver::ValidateFeatureSupport messages (§10.3) on the value's own `feature_support` | | OPTION_NAME (→ no position) | V | yes 226 |
| 7.14 | ValidateOptions(enum value) | `Custom JSON strings cannot contain embedded null characters.` | | OPTION_VALUE | V | yes 232 |
| 7.15 | ValidateOptions(enum value) | `Custom JSON string "$s" parses as integer $i, which does not match the enum value's number $n.` | custom string is an int32 ≠ number | OPTION_VALUE | V | yes 231 |

## 8. Field option / feature validation (ValidateOptions, ValidateFieldFeatures, ValidateFileFeatures, proto3)

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 8.1 | ValidateOptions(field) | §10.3 messages for the field's `feature_support`, then §10.4 for each enum value of its enum type | `EnforceFeatureSupportValidation` (on in protoc) | OPTION_NAME (→ no position) | V | yes 216-225 |
| 8.2 | ValidateOptions(field) | `ctype option is not allowed under edition 2024 and beyond. Use the feature string_type = VIEW\|CORD\|STRING\|... instead.` | edition ≥ 2024 and ctype set | TYPE | V | yes 090; control 255 |
| 8.3 | ValidateOptions(field) | `[lazy = true] can only be specified for submessage fields.` | lazy or unverified_lazy on non-TYPE_MESSAGE | TYPE | V | yes 091, 247 |
| 8.4 | ValidateOptions(field) | `Extensions cannot be marked as unverified_lazy.` | | TYPE | V | yes 092 |
| 8.5 | ValidateOptions(field) | `[packed = true] can only be specified for repeated primitive fields.` | options.packed && !is_packable (proto2/proto3; editions hit 8.17 first) | TYPE | V | yes 093, 094 |
| 8.6 | ValidateOptions(field) | `Extensions of MessageSets must be optional messages.` | extendee has message_set_wire_format and extension is required/repeated/non-message | TYPE | V | yes 096, 097 |
| 8.7 | ValidateOptions(field) | `MessageSets cannot have fields, only extensions.` | | NAME | V | yes 095 |
| 8.8 | ValidateOptions(field) | `Extensions to non-lite types can only be declared in non-lite files.  Note that you cannot extend a non-lite type to contain a lite type, but the reverse is allowed.` | lite file extends non-lite message | EXTENDEE | V | yes 098 |
| 8.9 | ValidateJSType | `Illegal jstype for int64, uint64, sint64, fixed64 or sfixed64 field: $JSTYPE` | 64-bit int with jstype other than NORMAL/STRING/NUMBER | TYPE | V | no (enum has only those 3 values) |
| 8.10 | ValidateJSType | `jstype is only allowed on int64, uint64, sint64, fixed64 or sfixed64 fields.` | non-normal jstype on other types | TYPE | V | yes 109 |
| 8.11 | ValidateOptions(field) | `option json_name is not allowed on extension fields.` | extension with json_name ≠ default | OPTION_NAME | V | yes 110 |
| 8.12 | ValidateOptions(field) | `json_name cannot have embedded null characters.` | | OPTION_NAME | V | yes 111 |
| 8.13 | ValidateFileFeatures | `Required presence can't be specified by default.` | editions file whose resolved field_presence is LEGACY_REQUIRED | EDITIONS | V | yes 112 |
| 8.14 | ValidateFileFeatures | `File option java_string_check_utf8 is not allowed under editions. Use the (pb.java).utf8_validation feature to control this behavior.` | | EDITIONS | V | yes 113 |
| 8.15 | ValidateFieldFeatures | `Required label is not allowed under editions.  Use the feature field_presence = LEGACY_REQUIRED to control this behavior.` | | NAME | V | parser |
| 8.16 | ValidateFieldFeatures | `Group types are not allowed under editions.  Use the feature message_encoding = DELIMITED to control this behavior.` | | NAME | V | parser |
| 8.17 | ValidateFieldFeatures | `Field option packed is not allowed under editions.  Use the repeated_field_encoding feature to control this behavior.` | editions and options.has_packed | NAME | V | yes 114 |
| 8.18 | ValidateFieldFeatures | `Implicit presence fields can't specify defaults.` | singular, no presence, has default | NAME | V | yes 115 |
| 8.19 | ValidateFieldFeatures | `Implicit presence enum fields must always be open.` | singular, no presence, closed enum | NAME | V | yes 116 |
| 8.20 | ValidateFieldFeatures | `Extensions can't be required.` | extension resolved LEGACY_REQUIRED | NAME | V | yes 117 |
| 8.21 | ValidateFieldFeatures | `Oneof fields can't specify field presence.` / `Repeated fields can't specify field presence.` / `Extensions can't specify field presence.` (not for LEGACY_REQUIRED) / `Message fields can't specify implicit presence.` | explicit field_presence on such fields (skipped for synthesized map-entry fields) — first matching branch only | NAME | V | yes 118-121 |
| 8.22 | ValidateFieldFeatures | `Only repeated fields can specify repeated field encoding.` | | NAME | V | yes 122 |
| 8.23 | ValidateFieldFeatures | `Only string fields can specify utf8 validation.` | not string and not a map with a string key/value | NAME | V | yes 123; control 127 |
| 8.24 | ValidateFieldFeatures | `Only repeated primitive fields can specify PACKED repeated field encoding.` | | NAME | V | yes 124 |
| 8.25 | ValidateFieldFeatures | `Only message fields can specify message encoding.` | non-message or map field with explicit message_encoding | NAME | V | yes 125, 126 |
| 8.26 | ValidateProto3Message | `Extension ranges are not allowed in proto3.` | | NUMBER (first range) | V | yes 080 |
| 8.27 | ValidateProto3Message | `MessageSet is not supported in proto3.` | | NAME | V | yes 081 |
| 8.28 | ValidateProto3Field | `Extensions in proto3 are only allowed for defining options.` | extendee not a descriptor.proto *Options message | EXTENDEE | V | yes 082 |
| 8.29 | ValidateProto3Field | `Required fields are not allowed in proto3.` | | TYPE | V | yes 086 |
| 8.30 | ValidateProto3Field | `Explicit default values are not allowed in proto3.` | | DEFAULT_VALUE | V | yes 084 |
| 8.31 | ValidateProto3Field | `Enum type "$enum" is not an open enum, but is used in "$msg" which is a proto3 message type.` | closed enum used by a proto3 message (incl. synthesized map entry — no position) | TYPE | V | yes 083, 253 |
| 8.32 | ValidateProto3Field | `Groups are not supported in proto3 syntax.` | | TYPE | V | yes 085 |
| 8.33 | ValidateOptions(service) | `Files with optimize_for = LITE_RUNTIME cannot define services unless you set both options cc_generic_services and java_generic_services to false.` | | NAME | V | yes 160 |

## 9. Visibility (edition 2024+)

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 9.1 | Symbol::IsVisibleFrom / GetVisibilityError (used by CrossLinkField type & extendee, CrossLinkMethod in/out) | `Symbol "$full", defined in "$file" $usage is not visible from "$this". $reason and cannot be accessed outside its own file` with $reason = `It is explicitly marked 'local'` or `It defaulted to local from file-level 'option features.default_symbol_visibility = '$VIS';` (sic quoting) | message/enum from another file whose effective visibility is LOCAL: explicit `local`, or unset with default_symbol_visibility LOCAL_ALL/STRICT, or EXPORT_TOP_LEVEL and nested. Default: ≤2023 EXPORT_ALL, 2024 EXPORT_TOP_LEVEL, 2026 STRICT. Checked regardless of the *importer's* syntax | TYPE / EXTENDEE / INPUT_TYPE / OUTPUT_TYPE | X | yes 161-167, 250 |
| 9.2 | SymbolChecker | `"$full" is a nested message and cannot be `export` with STRICT default_symbol_visibility. It must be moved to top-level, ideally in its own file in order to be `export`.` | nested message explicitly `export` and its resolved default_symbol_visibility is STRICT | SYMBOL (→ no position) | Y | yes 168, 171 |
| 9.3 | SymbolChecker | `"$full" is a nested enum and cannot be marked `export` with STRICT default_symbol_visibility. It must be moved to top-level, ideally in its own file in order to be `export`. For C++ namespacing of enums in a messages use: `local message <OuterNamespace> { export enum $full {...} reserved 1 to max; }`` | nested `export` enum under STRICT that is not "namespaced" (container top-level, local, single `reserved 1 to max`) | SYMBOL | Y | yes 169; control 170 |

## 10. Features & feature support

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 10.1 | ResolveFeaturesImpl | `Features are only valid under editions.` | proto2/proto3 descriptor with explicit `features` | NAME (file: EDITIONS) — so no position for oneofs/extension ranges | F | yes 128-130, 248, 249 |
| 10.2 | ResolveFeaturesImpl → ValidateMergedFeatures | ``Feature field `$field` must resolve to a known value, found $UPPER_UNKNOWN`` | merged value of a global feature is invalid or `*_UNKNOWN` (field_presence, enum_type, repeated_field_encoding, utf8_validation, message_encoding, json_format, enforce_naming_style, default_symbol_visibility, enforce_proto_limits) | NAME (file: EDITIONS) | F | yes 131, 132 |
| 10.3 | FeatureResolver::ValidateFeatureSupport | `$full was deprecated before it was introduced.` / `$full is deprecated but does not specify a deprecation warning.` / `$full specifies a deprecation warning but is not marked deprecated in any edition.` / `$full was deprecated after it was removed.` / `$full was removed before it was introduced.` / `$full has been removed but does not specify a removal error.` (not when introduced == removed) / `$full specifies a removal error but is not marked removed in any edition.` | inconsistent `feature_support` on a field (8.1) or enum value (7.13); first failure only | OPTION_NAME | V | yes 216-222, 226 |
| 10.4 | ValidateEnumValueFeatureSupport | `value $v was introduced before $field was.` / `value $v was removed after $field was.` / `value $v was deprecated after $field was.` (after 10.3 on the merged support) | enum value support window widens its field's (only if both set) | OPTION_NAME | V | yes 223-225 |
| 10.5 | ValidateSingleFeatureLifetimes | `$name wasn't introduced until edition $E1 and can't be used in edition $E` | any set field / enum value (recursively, in features *and* options, incl. custom options) whose feature_support.edition_introduced > file edition. Editions print as `2023`, `2024`, `PROTO3`… | NAME (→ element's NAME; file → package stmt line, see 205) | D | yes 205-208, 212, 215, 233 |
| 10.6 | ValidateSingleFeatureLifetimes | `$name has been removed in edition $E$err` ($err = `: removal_error` if set) | edition ≥ edition_removed | NAME | D | yes 209, 210, 214 |
| 10.7 | ValidateSingleFeatureLifetimes | **warning** `$name has been deprecated in edition $E: $warning` | edition ≥ edition_deprecated (not removed); only for direct input files | NAME | D | yes 211, 213 (exit 0) |
| 10.8 | feature_resolver.cc ValidateDescriptor / ValidateExtension / ValidateFieldDescriptor / CompileDefaults / FillDefaults (`Feature field $f has no feature support specified.`, `... is an unsupported repeated field.`, `Unknown extension of $FeatureSet.`, `Parsing error in edition_defaults ...`, …) | | only when compiling feature-set defaults for generator-declared feature extensions | — | — | no (not via `--descriptor_set_out`) |

## 11. Extension declarations

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 11.1 | ValidateExtensionRangeOptions | `Cannot mark the extension range as UNVERIFIED when it has extension(s) declared.` | explicit verification = UNVERIFIED with declarations; **returns** (skips remaining ranges) | EXTENDEE (range → no position) | V | yes 149 |
| 11.2 | ValidateExtensionDeclaration | `Extension declaration number $n is not in the extension range.` | | NUMBER (range) | V | yes 140 |
| 11.3 | ValidateExtensionDeclaration | `Extension declaration number $n is declared multiple times.` | within one range | NUMBER | V | yes 141 |
| 11.4 | ValidateExtensionDeclaration | `Extension declaration #$n should have both "full_name" and "type" set.` | exactly one of them set, or neither and not reserved | EXTENDEE (→ no position) | V | yes 142, 143 |
| 11.5 | ValidateExtensionDeclaration | `Extension field name "$name" is declared multiple times.` | full_name repeated across all ranges of the message; returns from this range | NAME (→ no position) | V | yes 144, 145 |
| 11.6 | ValidateExtensionDeclaration | `"$sym" must have a leading dot to indicate the fully-qualified scope.` | full_name, or non-scalar type, lacks leading `.` | NAME | V | yes 146, 148 |
| 11.7 | ValidateExtensionDeclaration | `"$sym" contains invalid identifiers.` | ValidateQualifiedName fails (empty component / bad char; digits-first components are *accepted*) | NAME | V | yes 147 |
| 11.8 | ValidateOptions(field) | `Cannot use number $n for extension field $full, as it is reserved in the extension declarations for message $msg.` | | EXTENDEE | V | yes 152 |
| 11.9 | ValidateOptions(field) | `Missing extension declaration for field $full with number $n in extendee message $msg. An extension range must declare for all extension fields if its verification state is DECLARATION or there's any declaration in the range already. Otherwise, consider splitting up the range.` | no matching declaration and (range has declarations or verification == DECLARATION) | EXTENDEE (no position unless first field of the extend block) | V | yes 153, 154 |
| 11.10 | CheckExtensionDeclarationFieldType | `"$msg" extension field $n is expected to be type "$decl", not "$actual".` (non-scalar declared types get a leading `.` added) | skipped if errors already exist | EXTENDEE | V | yes 155, 156 |
| 11.11 | CheckExtensionDeclaration | `"$msg" extension field $n is expected to have field name "$decl", not ".$actual".` | | EXTENDEE | V | yes 157 |
| 11.12 | CheckExtensionDeclaration | `"$msg" extension field $n is expected to be repeated.` / `... optional.` | repeated flag mismatch | EXTENDEE | V | yes 158, 159 |

## 12. Post-validation passes

| # | Function | Message template | Condition | Loc | Ph | Reach / cases |
|---|---|---|---|---|---|---|
| 12.1 | LogUnusedDependency | **warning** `Import $file is unused.` (error if the input was registered with is_error=true — not in protoc) | direct input file; dependency (regular *or* `import option`) never used for symbol/option lookup; deps that themselves have public imports and `import public` deps are not tracked; suppressed if any error. Order of several warnings is **nondeterministic** (absl::flat_hash_set) | IMPORT | U | yes 172, 176, 245; controls 173-175, 177 |
| 12.2 | ValidateNamingStyle(file) | `Package name $pkg $reason (features.enforce_naming_style = STYLE_LEGACY can be used to opt out of this check)` | non-empty package fails IsValidLowerSnakeCaseName (dots allowed) | NAME | N | yes 178, 179 |
| 12.3 | ValidateNamingStyle(message/enum/service/method) | `Message name $n $reason (… STYLE_LEGACY …)` / `Enum name …` / `Service name …` / `Method name …` | IsValidTitleCaseName: $reason ∈ `is empty`, `should be TitleCase` (non-alnum), `should begin with a capital letter` | NAME | N | yes 180, 181, 185, 188, 189 |
| 12.4 | ValidateNamingStyle(field/oneof) | `Field name $n $reason (…)` / `Oneof name …` | IsValidLowerSnakeCaseName: `is empty`, `should be lower_snake_case` (chars ∉ [a-z0-9_]), `should begin with a lower case letter`, `contains style violating underscores` (leading/trailing `_`, or `_` followed by a non-letter) | NAME (oneof → no position) | N | yes 182-184 |
| 12.5 | ValidateNamingStyle(enum value) | `Enum value name $n $reason (…)` | IsValidUpperSnakeCaseName (`should be UPPER_SNAKE_CASE`, `should begin with an upper case letter`, underscores) | NAME | N | yes 186, 187 |
| 12.6 | ValidateNamingStyle(field/oneof) | `Field name $n should not be named descriptor. This can cause collisions in generated code. (features.enforce_naming_style = STYLE2024 can be used to opt out of this check)` / `… should not begin with $prefix if a field named $base exists. …` (prefixes has_/get_/set_/clear_) / `… should not end with _value if a field named $base exists. …` | STYLE2026 (edition 2026 default) and IsValidFieldNonCollisionName fails (base may be a field or oneof) | NAME | N | yes 192-195; controls 196, 197 |
| 12.7 | ValidateProtoLimits | `Message name $n should not contain more than 1500 fields (features.enforce_proto_limits = LEGACY_NO_EXPLICIT_LIMITS can be used to opt out of this check)` | edition 2026 default; > 1500 fields | NAME | L | yes 199; controls 200, 201 |
| 12.8 | ValidateProtoLimits | `Message name $n should not contain more than 1000 oneofs (…)` | > 1000 real oneofs | NAME | L | yes 203 |
| 12.9 | ValidateProtoLimits | `Oneof name $n should not contain more than 1200 fields (…)` | | NAME (→ no position) | L | yes 204 |
| 12.10 | ValidateProtoLimits | `Enum name $n should not contain more than 1700 values (…)` | | NAME | L | yes 202 |

---

## Binary (36.2) vs source (main) differences observed

* `Exceeds Maximum Package Depth` fires at > 100 dots in the binary (source: `kPackageLimit = 64`).
* `Messages with map_entry set must have at least 2 fields.` is not in the binary at all.
* The `option`/`weak` import edition checks in ValidateOptions(file) are shadowed by parser messages
  with different wording.

## Rules with no case (summary)

no: 1.1, 1.5, 2.6-2.8, 2.13, 5.1, 5.10, 5.14, 5.17, 5.21, 6.1, 6.3, 6.4, 6.5, 8.9, 10.8 ·
parser: 1.7, 1.8, 2.4, 2.5, 2.15, 2.16, 5.4, 5.5, 5.7, 6.2, 6.6, 6.8, 8.15, 8.16 ·
huge: 1.9, 2.3, 4.5, 7.2.
