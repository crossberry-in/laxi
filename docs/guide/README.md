# Laxi guides

Offline reference cards in `share/guide/` (`share/laxi/guide/` on Windows); work outside a project.

`laxi guide` prints a one-screen start, `laxi guide std` everyday `std` signatures, `laxi pkg search [query]` the offline package catalog (check before hand-rolling), and `laxi guide <topic>` a card:

| Topic | Covers |
| --- | --- |
| [`language`](language.md) | Syntax, types, structs/enums, pattern matching, traits, generics, loops, closures, visibility |
| [`ownership`](ownership.md) | Borrows, mut/move at call sites, linear types, 24-byte buffers, views, clone ladder |
| [`effects`](effects.md) | needs/fails/provide, try/catch, ?/??, defer/errdefer, diagnostic codes |
| [`bytes`](bytes.md) | Bytes, [u8], str vs `Vec<u8>`, what copies vs borrows, UTF-8, Reader, bind.Pack |
| [`packages`](packages.md) | package.laxi, workspace.laxi, laxi pkg, laxi toolchain, and a list of Laxi's own packages |
| [`concurrency`](concurrency.md) | Tasks, PoolTasks, scoped parallelism, channels, Mutex, atomics, cancellation |
| [`testing`](testing.md) | test blocks, assert, dbg(), TempDir, MemFs, laxi test flags, --seeds, pkg/verify |
| [`ui`](ui.md) | pkg/ui native GUI, pkg/tui terminal UI, pkg/terminal (App, Style, tokens) |
| [`perf`](perf.md) | laxi profile, laxi bench, @budget, @overflow, SIMD, hidden clones, files and sockets |
| [`ffi`](ffi.md) | Declaring C code, extern service, @export, abi.C, library builds, WebAssembly |
| [`style`](style.md) | Everyday Prefer/Avoid idioms, package/file layout, visibility, fluent config, build DSLs |
| [`naming`](naming.md) | Canonical vocabulary, lookup/ownership suffixes, predicates, avoiding stutter |
| [`traps`](traps.md) | Common compiler/runtime traps, CLI refusals, and what Laxi does not have yet |
| [`upgrading`](upgrading.md) | laxi update, toolchain use, UPGRADE.md, api-diff.txt, pkg update, rewrite, lint --fix |

## Changing a card

1. Edit the card here. [`topics.tsv`](topics.tsv) holds each card's title, summary and size limit; copy a changed summary into the table above.
2. Put its `laxi` code in [`examples_tests.laxi`](examples_tests.laxi) too, so CI compiles it. Code that needs `pkg/ui` goes in [`guide_tests.laxi`](../../pkg/ui/app/guide_tests.laxi).
3. Run `laxi-dev gen-guide --check` (releases stage expanded cards to `share/guide/`).

`<!-- include: path -->` on its own line pulls in a whole file. `packages.md` uses it for the package list.
