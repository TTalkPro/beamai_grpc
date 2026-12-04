# beamai_protobuf

English | [中文](README.md)

protobuf runtime. Generated code depends only on this app, and this app has no third-party dependencies.

Covers the wire format, the descriptor registry, extensions, JSON mapping (`bpb_json`), text format (`bpb_text`) and
well-known type helpers. Facade: `beamai_protobuf` (`to_json` / `from_json`, `to_text` / `from_text`, ...).

Design (Chinese): [protobuf-runtime.md](../../designs/protobuf-runtime.md)
