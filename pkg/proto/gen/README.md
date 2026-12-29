# proto.gen

Pure-Laxi (`caps: []`) Protobuf v3 schema front end and deterministic code generator. No FFI and
no file I/O: CLI handling, import loading from disk, and output writes live in
[`apps/bproto`](../../../apps/bproto/README.md).

## What it generates

- **`<stem>.pb.laxi`** (`generate/generate.laxi`, `generate/types.laxi`, `generate/codec.laxi`): open
  enums, message structs with `write`/`encode`/`decode`/`merge_reader` calling
  [`pkg/proto`](../README.md), oneof enums, synthetic map-entry structs, and per-service
  method descriptors (`<SERVICE>_SERVICE`, `proto.MethodDesc` constants, `<SERVICE>_METHODS`).
  A declared `UNKNOWN` becomes `Unknown_` and a field or oneof named `unknown` becomes
  `unknown_`, leaving `Unknown(i32)` and `unknown` for unrecognized wire data. Enum and
  oneof variants starting with a digit after conversion take a `V` prefix.
- **`<stem>.grpc.laxi`** (`generate/grpc.laxi`): optional typed gRPC sidecars for files declaring
  services (client, call/stream handles, server trait, and `grpc.ServerHandler` dispatcher calling
  [`pkg/grpc`](../../grpc/README.md)). Message-only files emit no sidecar.
- **`bproto.manifest`** (`render_manifest`): sorted tab-separated rows of `source_sha256`,
  `source_path`, and `output_path`. For descriptor inputs, `render_descriptor_manifest`
  uses a distinct header and prepends the SHA-256 of each output to its row.

## Main entrypoints

- **`.proto` sources (`api.laxi`):** `build_schema`, `build_schema_grpc`, `build_one`,
  `build_one_grpc`. The `*_grpc` variants include names emitted only by `.grpc.laxi` sidecars.
- **Descriptor sets (`descriptor.laxi`):** `build_schema_from_descriptor`,
  `build_schema_from_descriptor_grpc` decode binary
  `google.protobuf.FileDescriptorSet` bytes into the same `RawFile` AST as `parse_proto`
  (`lexer.laxi`, `parse.laxi`), sharing `build_from_raw` validation (`resolve.laxi`,
  `validate.laxi`).
- **Reverse emission (`emit_proto.laxi`, `descriptor_write.laxi`):** `emit_proto_with`, `emit_proto_all` (canonical byte-stable `proto3` and `edition = "2024"` text with sorted imports, `reserved`, `deprecated`, and `///` comments), plus `encode_descriptor_set` (binary `FileDescriptorSet` + `SourceCodeInfo` over `proto.Writer`).
- **Lockfile & breaking checks (`lock.laxi`, `breaking.laxi`):** `build_lock`, `render_lock`, `parse_lock` (SHA-256-sealed canonical `proto.lock`), and `check_breaking` / `render_breaking` across `WIRE`, `WIRE_JSON`, `PACKAGE`, and `FILE` tiers.
- **Emission (`generate/generate.laxi`, `generate/grpc.laxi`):** `generate_content`, `generate_file`,
  `generate_all`, `generate_selected`, `render_manifest`; gRPC sidecars use `generate_grpc_content`,
  `generate_grpc_file`, `generate_all_grpc`, `generate_selected_grpc`. `render_diagnostics`
  (`model.laxi`) formats `SchemaResult.diagnostics`.

## Limits

A schema holds at most `MAX_SCHEMA_FILES` (8,192) files and nests messages at most
`MAX_NESTING_DEPTH` (100) levels. Larger inputs return a diagnostic and no schema.

## See also

- CLI flags, exit codes, and path/manifest safety: [`apps/bproto/README.md`](../../../apps/bproto/README.md)
- Wire codecs and decoding limits: [`pkg/proto/README.md`](../README.md)
- Tests (`proto_gen_tests.laxi`, `generate_grpc_tests.laxi`, `descriptor_tests.laxi`,
  `diag_tests.laxi`): run `laxi test pkg/proto/gen/`.
