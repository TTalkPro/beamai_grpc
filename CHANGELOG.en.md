# Changelog

English | [中文](CHANGELOG.md)

## Unreleased

- Fixes (second review):
  - **Send backpressure:** while waiting for gun's buffer to drain, incoming messages are now processed normally, so
    hedged calls no longer get stuck.
  - **ORCA:**
    - report values are stored as the bit pattern of the float, so very large values no longer crash the call or the
      subchannel, and very small values are no longer lost;
    - a negative eps counts as 0 and non-finite values are ignored, so they can no longer crash the channel process
      with a division by zero;
    - changing the config no longer stacks up extra weight-update timers;
    - callers waiting for the channel to become ready are now answered even when the first picker built is weighted.
  - **channelz:**
    - lists and pagination are ordered by id (they could skip or repeat entries before);
    - socket streams count as succeeded or failed by END_STREAM, as A14 defines;
    - a channel's target shows the target the user wrote.
  - **Binary logging:**
    - when a call ends, the client logs any messages it has received but not yet handed out;
    - a call ended locally (cancel / deadline / forget) is logged as CANCEL only;
    - the server's authority includes the port.
- Client precise send backpressure: when gun's `stream_info` reports `local_buffer_size` (TTalkPro/gun patch), `send`
  waits while more than `send_buffer` bytes are queued, and stops waiting when the stream ends, the connection drops,
  or the deadline passes. With a gun that does not report it, only the mailbox sync is done, as before.
- Dependencies:
  - gun now comes from the fork https://github.com/TTalkPro/gun, tag `2.8.0-patch`, which adds the HTTP/2 option
    `notify_goaway` and `local_buffer_size` in `stream_info`;
  - cowlib now comes from its master branch, which that gun needs;
  - too_many_pings is now detected on idle connections as well.

  Publishing to hex is blocked until these git dependencies are resolved.
- ORCA (gRFC A51):
  - server option `orca => #{recorder, per_call, oob, min_report_interval}`;
  - load is recorded per server or per call (`bgs_orca`);
  - each call's report goes into the trailer `endpoint-load-metrics-bin`;
  - out-of-band service `xds.service.orca.v3.OpenRcaService`;
  - client side: `bgc_orca:load_report/1`.
- Load-balancing policy `weighted_round_robin` (gRFC A58): weights are computed from the load the backends report,
  either per call or out of band. `bgc_lb` gains the optional callbacks `orca/1`, `weights/2` and `update_period/1`.
- channelz (gRFC A14):
  - the server option `channelz => true` serves `grpc.channelz.v1.Channelz`;
  - state, counters and traces for servers, listeners, server connections, channels, subchannels and client
    connections are always collected (`bg_channelz`);
  - the `beamai_grpc` application now has its own supervision tree (the registry process), so it must be started
    before use; the two applications that depend on it start it automatically.
- Binary logging (gRFC A16):
  - server and channel option `binary_log => #{filter => Filter, sink => Sink}`;
  - the filter syntax is the same as `GRPC_BINARY_LOG_FILTER`;
  - the sink is a function, `{Module, Arg}`, or the built-in file sink `bg_binlog_file` (length-prefixed, same format
    as grpc-go);
  - the client logs at the call level. See designs/binlog.md.
- protobuf text format:
  - generated modules export `to_text/2,3` and `from_text/2,3` (runtime `bpb_text`, facade
    `beamai_protobuf:to_text/from_text`);
  - covers groups / DELIMITED, extensions, expanded Any, reserved field names and printing unknown fields
    (`print_unknown`);
  - all 909 cases of the conformance text format suite pass.

  Generated modules need to be regenerated.
- Faster decoding in generated code: from 0.5–0.7× gpb's speed to 0.8–0.9× (Tree is faster than gpb). Done by
  pre-filling accumulators with zero values, matching short values in function heads, unrolling varints and inlining
  small functions. Generated modules need to be regenerated; decoding results are unchanged.
- Client:
  - service config from DNS TXT records (gRFC A2), channel option `dns_service_config` (off by default);
  - dns targets accept an authority (`dns://10.0.0.53/host:port` queries that DNS server directly);
  - the resolver behaviour can return a service config.
- Fixes (first review):
  - **grpc-web:** text mode dropped the tail or delayed a message by one frame; rejections lacked CORS headers;
    invalid base64 crashed.
  - **Connection age:** `max_connection_age_grace => infinity` was really about 31 s; the connection-age process stopped
    working after a listener restart.
  - **Hedging and retries:**
    - hedged streaming calls hung;
    - a deadline expiring during backoff crashed (this affected retryPolicy as well);
    - `nonFatalStatusCodes: []` was rejected;
    - pushback was ignored.
  - **records mode:** enum fields crashed, map fields had wrong defaults, and unknown fields and extensions were
    dropped.
  - **maps mode:** the specs in generated code were loosened, so the bootstrap check failed.
- A wrong server option (`max_connection_age` etc.) makes `start/2` return `{error, {bad_option, K, V}}`;
  `child_spec/2` raises the same error.
- Client hedging (gRFC A6): the service config accepts `hedgingPolicy`.
  - **Options:** `maxAttempts` counts the first attempt and is 2–5; `hedgingDelay` defaults to 0;
    `nonFatalStatusCodes` defaults to an empty list; `hedgingPolicy` and `retryPolicy` are mutually exclusive.
  - **Behaviour:**
    - the first request goes out immediately, then a new attempt is sent in parallel every `hedgingDelay`;
    - the first attempt to receive response headers commits the call: the other hedges are cancelled and the replay
      buffer is cleared;
    - a Trailers-Only failure whose status is in `nonFatalStatusCodes` ends only that attempt and the other hedges
      continue; otherwise the others are cancelled and the error is returned;
    - no new hedges are sent when `retryThrottling` is out of tokens.
- Server grpc-web support (PROTOCOL-WEB.md):
  - the option `grpc_web => true | #{cors => Origin}` enables an HTTP/1.1 listener;
  - supports `application/grpc-web[+proto|+json]` and `application/grpc-web-text[+proto|+json]`;
  - trailers go in the last frame of the response body, and text mode does incremental base64;
  - CORS headers for ordinary RPCs and `OPTIONS` preflight are implemented.
- Generator option `msg_format` for message representation (`maps` by default / `records` / `native_records`):
  - `records` converts records at the encode / decode / merge / verify / JSON public API boundary and still uses maps
    internally;
  - `native_records` generates and exports native records in Erlang's experimental syntax in the `.erl`, and the
    `.hrl` refers to them with `-import_record`;
  - wired into the command line `--msg_format`, the protoc plugin option `msg_format` and the rebar3 plugin option
    `msg_format`.

  `native_records` is experimental: OTP 28 cannot compile it, and it has not been checked on an OTP that implements
  EEP 79.
- protoc plugin `protoc-gen-beamai`:
  - reads a `CodeGeneratorRequest` and generates message code and gRPC stubs by the same rules as direct compilation;
  - supports module names, oneof, JSON, unknown fields and the `grpc=server|client|both` (or `grpc=server,client`)
    parameter;
  - the response declares support for proto3 `optional` and editions (`EDITION_PROTO2` to `EDITION_2026`);
  - plugin mode must be entered explicitly: run it under the name `protoc-gen-beamai` (`rebar3 escriptize` creates
    the symlink) or set `BEAMAI_PROTOC_PLUGIN=1` (`scripts/check-plugin.sh`).
- The server option `reflection` accepts `#{deps => all | none}`: with `none` reflection returns only the requested
  file, without transitive dependencies (default `all`, as in grpc-go).
- Server connection age limits: `max_connection_age` (milliseconds) and `max_connection_age_grace`
  (`MAX_CONNECTION_AGE` / `MAX_CONNECTION_AGE_GRACE`).
  - One process per server scans the connections periodically.
  - When a connection expires (±10% jitter), `sys:terminate/3` makes cowboy do a graceful GOAWAY, and the connection
    is killed if it hasn't finished when the grace period ends.
  - Open streams run to completion (`bgs_conn_age`).
- Server options: `max_recv_window` (per-stream receive window, default 1 MiB) and `max_pending` (limit on data
  forwarded but not yet taken, default 1 MiB). `max_recv_message_size` / `max_send_message_size` can be a table that
  overrides the limit per method (`:path`) or per service name.
- Performance:
  - common content types (`application/grpc`, `application/grpc+proto`, `application/grpc+json`) and subtypes
    (`proto` / `json`) take a fast path instead of calling `string:lowercase` on every RPC;
  - the `grpc-accept-encoding` value is cached in persistent_term;
  - the server's fixed response headers are computed once per stream;
  - incoming request headers are checked for reserved keys before key validity.
- Built-in services (M11):
  - `grpc.health.v1.Health` (Check / List / Watch, `beamai_grpc_health:set_status/3`, set to NOT_SERVING first on
    shutdown);
  - `ServerReflection` from `grpc.reflection.v1` / `v1alpha`;
  - server options `health` / `reflection`, off by default;
  - grpcurl acceptance script `scripts/check-grpcurl.sh`.
- Interop (M11): `test/interop/` (TestService server and client). `test/interop/run.sh self | go-client | go-server`
  passes in both directions against grpc-go v1.72.0.
- Benchmarks (M11): `test/bench/run.sh` (ghz, compared with grpcbox, reduction shares of the connection process /
  handler); results in `designs/bench-grpc.md`.
- Example `examples/route_guide` (all four call types); notes on migrating from grpcbox in
  `docs/grpcbox-migration.md`.
- Looser server HTTP/2 flood limits by default (100000 frames, 200 RST_STREAMs and 1000 cancellations per second):
  with cowboy's defaults the server sent GOAWAY ENHANCE_YOUR_CALM at a few thousand unary calls per second.
- Fix: encoding and decoding failed with `unknown_message` when a service's request / response type was an imported
  message (`bg_codec:pb_for/2`).
- `bg_frame` option `flags`: deframing also returns the compression flag; server `bgs_ctx:request_compressed/1` and
  `bgs_stream_ref:last_compressed/1`.
- Client: when gun supports `notify_goaway`, it is used automatically to detect too_many_pings (including on idle
  connections); with a gun that does not, it is inferred from cancelled streams (patch
  `patches/gun-2.8.0-notify-goaway.patch`).
- Umbrella skeleton: beamai_protobuf, beamai_protoc, rebar3_beamai_grpc, beamai_grpc, beamai_grpc_server,
  beamai_grpc_client.
- `scripts/fetch-refs.sh`: fetches reference material, google/rpc protos and protoc at pinned commits.
- beamai_protobuf: wire primitives `bpb_wire`, UTF-8 validation `bpb_utf8`, unknown-field utilities `bpb_unknown` (M1).
- beamai_protoc: lexer `bpc_scan`, parser `bpc_parse` (proto2 / proto3 / Edition 2023 / 2024, with error recovery),
  aggregate values `bpc_textfmt`, diagnostics `bpc_diag` (M2).
- beamai_protoc middle end (M3):
  - modules:
    - `bpc_front`, the driver, processes files one by one in dependency order, as protoc does;
    - `bpc_imports`, and `bpc_symbols` for C++-style scope lookup;
    - `bpc_ir`, an IR shaped like FileDescriptorProto;
    - `bpc_options`: built-in and custom options, aggregate values, Any, MessageSet;
    - `bpc_features`: defaults computed from descriptor.proto at build time, legacy conversion, inheritance, lifetime
      checks;
    - `bpc_locs`, a location table for diagnostics;
  - warnings for unused imports;
  - descriptors for the 210-file corpus are byte-identical to protoc 36.2.
- beamai_protoc middle end completed with build / cross-link / validation stages: `bpc_build`, `bpc_link`,
  `bpc_validate` (ValidateOptions, map conflicts, naming style, size limits, STRICT visibility). `bpc_front` now
  follows protoc's depth-first BuildFile. Diagnostics for 239 negative cases match protoc 36.2 line for line.
- Edition 2026 is now supported by default (protoc 36.2 supports it officially). UNSTABLE still requires
  `experimental_editions`, and follows protoc in switching to the fixed-width integer type table (`int32` →
  sfixed32, new names such as `varint32`).
- The AST records the positions protoc uses in errors: `type_pos`, `number_pos`, option `name_pos` / `value_pos`,
  range `range_pos`, `extendee_pos`, and rpc type positions; rpc nodes gain `body`.
- Diagnostic output is now identical to protoc: errors have no `error:` prefix and are printed in the order produced.
- beamai_protoc code generation (M4):
  - encode / decode / merge / verify / introspection for the maps representation (`bpc_gen_*`);
  - public API `beamai_protoc:compile_file/2` etc.;
  - descriptor and WKTs are bootstrapped into beamai_protobuf (`scripts/bootstrap.sh [--check]`);
  - matches gpb in randomized cross-checks;
  - benchmarks in `designs/bench-protobuf.md`.
- beamai_protobuf runtime: `bpb_registry` (lazy scan + explicit registration), `bpb_ext` (lazy extension decoding),
  `bpb_descriptor`, facade `beamai_protobuf`.
- JSON mapping (M5):
  - `to_json` / `from_json` in generated modules, with field metadata in `'$json'/1`;
  - runtime `bpb_json`: options emit_defaults / use_proto_names / enum_as_int / ignore_unknown, special formats for
    WKTs, Any, extensions;
  - `bpb_wkt` helpers;
  - facade `beamai_protobuf:to_json/2,3`, `from_json/2,3`.
- Conformance:
  - `scripts/conformance.sh build | run` (runner 36.2 built in docker);
  - all 5648 binary + JSON cases pass, including Recommended;
  - the failure list `test/conformance/failure_list.txt` has a single justified Recommended entry.
- Binary decoding: an error is raised when a tag is longer than 5 bytes or a field number exceeds 2^29-1.
- gRPC client connection management (M10):
  - name resolution (`dns:///`, `ipv4:`, `ipv6:`, `unix:`, `unix-abstract:`, custom schemes can be registered,
    re-resolution and periodic refresh);
  - load-balancing behaviour `bgc_lb` (pick_first per A62, round_robin);
  - keepalive (A8);
  - GOAWAY handling and transparent retry;
  - channel idle timeout;
  - service config (loadBalancingConfig, methodConfig, retryPolicy, retryThrottling);
  - A6 retries (pushback, commit, retry buffer, `grpc-previous-rpc-attempts`).
- gRPC client basics (M9):
  - channel: static addresses, pick_first, connection state machine with backoff, `persistent_term` picker, wait
    queue, wait-for-ready;
  - the `bgc` call API: unary and streaming, receive backpressure, approximate send backpressure, deadlines,
    cancellation, compression, message size limits, interceptors and message hooks, telemetry;
  - TLS.
- The generated server-streaming client stub returns an error when sending fails (it used to crash).
- gRPC server (M8): a custom `cowboy_stream` handler on cowboy.
  - **Calls:** all four call types, pull-style stream handles, receive / send backpressure, deadlines, cancellation.
  - **Errors and limits:** errors and details, compression negotiation, message and header size limits.
  - **Extension points:** interceptors (including stream message hooks), auth, telemetry.
  - **Operations:** graceful shutdown, TLS (ALPN h2), `child_spec/2`.
