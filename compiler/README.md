# Compiler

Laxi's compiler, written in Laxi. To change it, follow the [compiler workflow](../docs/compiler-workflow.md). To see what a directory holds, run `laxi map compiler/own --docs`.

## Pipeline map

| Stage | Directories |
| --- | --- |
| Front end (lex, parse, AST, ingest, resolve) | `syntax/`, `ingest/`, `resolve/`, `rewrite/` |
| Types, derives & compile-time eval | `check/`, `derive/`, `eval/`, `comptime/` |
| Ownership, CFG & BIR verification | `cfg/`, `own/`, `prove/`, `bir/`, `ir/` |
| Code generation, linking & backends | `codegen/`, `emit/`, `llvm/`, `asm/`, `link/`, `dev/`, `dev_arm64/`, `dev_x64/` |
| Store, query engine & serialization | `store_v2/`, `query/`, `codec/` |
| Driver, diagnostics, lint & tooling | `drive/`, `drive_core/`, `diag/`, `print/`, `lint/`, `find/`, `lsp/`, `runner/` |

## Quick check

- Change syntax: see `syntax/` and run `laxi test compiler/syntax/parse_expr_tests.laxi` and `laxi test compiler/syntax/editor_drift_tests.laxi`.
- Change ownership: see `own/` and run `laxi test compiler/own/strict_tests.laxi`.
- Build a development compiler: `laxi build --dev laxi.drive.main -o /tmp/laxi-new`.
