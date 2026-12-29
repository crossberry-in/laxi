# Standard library

> [!WARNING]
> **`std.crypto` and Laxi's BLAKE3 implementation in `std.hash` are early pre-alpha and unaudited. Do not use them in production.** Their APIs will change. See [`crypto/`](crypto/README.md).

Laxi's standard library (`std`). Run `laxi map 'std.path.*' --docs` to list a namespace. For services such as `std.sys.Fs`, see [`laxi guide effects`](../docs/guide/effects.md); for conventions, see the [style guide](../docs/style.md).

## Layout

Core types, facades, and single-file modules live at the root of `std/` (such as `vec.laxi`,
`map.laxi`, `sort.laxi`, `log.laxi`, `slot_map.laxi`, `soa.laxi`, and `worklist.laxi`),
alongside focused subdirectories:

| Area | Subdirectories |
| --- | --- |
| Collections & data structures | `algebra/`, `btree/`, `bytes/`, `heap/`, `map/`, `patch/`, `vec/` |
| Text, encoding & web formats | `enc/`, `json/`, `mime/`, `parse/`, `text/`, `url/`, `utf16/` |
| Math & numerics | `bigint/`, `math/` |
| Compression, crypto & serialization | `bind/`, `bit/`, `compress/`, `crypto/` |
| OS, host services & FFI | `cpu/`, `ffi/`, `io/`, `mem/`, `os/`, `path/`, `sys/` |
| Concurrency, runtime & tooling | `cell/`, `cli/`, `hot/`, `meta/`, `perf/`, `rt/`, `sim/`, `sync/`, `test/`, `ws/` (compiler diagnostic and trace types) |

## Tests

```sh
laxi check std/
laxi test std/sort_tests.laxi
```
