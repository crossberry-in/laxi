# Architecture invariants and review bar

Status: normative

Enforce rules with types, `compiler/lint/`, `compiler/rewrite/`, and CI diff ratchets first; keep prose here to locate owners or guide review judgment.

## Where each rule lives

Edit each rule in its single owner; never duplicate.

| Topic | Owner |
|---|---|
| Workflow, tooling, zero back-compat, gates | [`AGENTS.md`](../AGENTS.md), [`compiler-workflow.md`](compiler-workflow.md) |
| Syntax, ownership, idioms, stateful layers | [`language.md`](../skills/laxi/references/language.md) |
| Style, naming, folders, visibility, APIs, DSLs, `@derive`, lint | [`style.md`](style.md) |
| Runtime and `std` defaults, trust boundaries | [`laxi-defaults.md`](laxi-defaults.md) |
| Invariants, canonical owners, PR checklist | This page |

## Core invariants

- **Stop instead of hacking.** Never duplicate, mirror, or stack workarounds around another module's analysis, parser, table, resolver, or invariant. Fix the root, or stop and report the gap.
- **No forced merging or surface bloat.** Keep distinct concepts separate. Do not widen `std` for trivial codec-local `const` tables, or `priv` types to `pub` for cross-file helpers (prefer free `priv fn`s; `pub fn Type.method` on a `priv` type only for dot syntax). Keep test-only helpers/oracles in `*_tests.laxi`.
- **Pure, tracked queries.** Producers implement `Stage<R>` over `R: Reads` (`pkg/core/query.laxi`) with no ambient FS, env, or cache. Every read (including absence) enters a canonically sorted `laxi_core.CacheKey`.
- **No new bespoke caches or hand-rolled keys.** Outside the digest/store owners below, add no persistent cache, sidecar, `*_DOMAIN` const, raw `std.hash.Blake3.derive_key` / `std.hash.blake3_derive_key` / unkeyed BLAKE3, or custom key-framing helper for compiler caching. *(target)* One closed domain registry, derived key encoder, and lookup path for post-query caches: one input struct is each step's sole arg and whole key; later steps key on earlier outputs, never re-derived inputs.
- **Cache-key soundness.** Use full 256-bit digests (never truncated), length-framed and variant-tagged fields (no raw concat; no `if x is .Some { pack }` without an `else` tag), preserving order unless order-independence is proven. Exclude zero-digest sentinels, `stat` metadata (accelerator only), and store-local ordinals from shared keys. Name new domains `laxi.*` (not `b2.*`/`k2.*`), bump versions on input changes, and register persistent caches with `laxi cache prune`. *(target)* Key objects by IR bytes plus resolved toolchain identity; keep IR-skipping keys workspace-local until recompute-and-compare passes; never share incrementally patched dev binaries.
- **No untracked bypass knobs.** Avoid new `LAXI_*` bypass/debug env vars. Env vars affecting compilation, output, or caching read via `compiler/drive_core/host.laxi` and enter `compiler/drive/test_run/verdicts.laxi` (guarded by `compiler/drive/test_run/verdict_env_drift_tests.laxi`).
- **No duplicate checks in scripts.** Put syntax, naming, and style rules in `compiler/lint/` or `compiler/rewrite/`, and formatting in `compiler/print/`, never duplicate regexes in `apps/bdev/` or shell scripts.

## Canonical owners

Check before adding a helper; query live symbols via `laxi map` / `laxi show`.

| Concern | Owner | Entry points |
|---|---|---|
| Lex, parse | `compiler/syntax/` | `parse`, `parse_lex`, `string_frame`, `declared_binding` |
| Resolve, privacy | `compiler/resolve/resolve.laxi`, `compiler/resolve/privacy.laxi` | `RefSite`, `Session`, `resolve_session_item`, `privacy_at_home` |
| Type check, sealing | `compiler/check/stage.laxi`, `compiler/check/seal.laxi`, `compiler/check/call/dot.laxi` | `check_subject_with_sig`, `SealPatch`, `dot_build_entries` |
| Ownership, liveness | `compiler/own/` | `LiveResult`, `FlowResult`, `plan_cfg`, `solve_scc_sigs_with` |
| Layout, ABI | `compiler/codegen/layout.laxi`, `compiler/codegen/abi.laxi`, `compiler/codegen/cabi.laxi` | `type_layout`, `struct_plan`, `param_abi`, `return_abi` |
| Tracked queries, cache keys | `pkg/core/query.laxi`, `pkg/core/cache.laxi`, `compiler/query/` | `Stage<R>`, `Reads`, `CacheKey`, `cache_key` |
| Digests, cache format | `pkg/core/identity.laxi`, `compiler/ir/hash.laxi`, `std/hash.laxi` | `laxi_core.digest`, `ContentDigest`, `CACHE_FORMAT`, `laxi.Hash` |
| Store, WAL, envelopes, packs | `compiler/store_v2/wal.laxi`, `compiler/store_v2/backing/pin.laxi` | `envelope`, `open_envelope`, `detach_shared_pack_at` |
| Cache roots, access, pruning | `compiler/host/cache_paths.laxi`, `compiler/drive_core/paths.laxi`, `compiler/drive/cache/` | `CacheEnv`, `CacheAccess`, `cache_override_dir`, `WorkspaceStore`, `is_cache_dir_usable` |
| Private dirs, POSIX masks | `compiler/dev/worker.laxi`, `compiler/drive_core/paths.laxi` | `GROUP_OTHER_WRITE_MASK`, `verify_private_dir`, `private_worker_dir_path` |
| Stage IDs, object cache | `compiler/drive_core/identity/stage_identity.laxi`, `compiler/emit/cc/objcache.laxi` | `StageIds`, `ObjCacheSelection`, `emit_host_obj_cache_select` |
| Env reads, drift table | `compiler/drive_core/host.laxi`, `compiler/drive/test_run/verdicts.laxi` | `env_text`, `env_is_one`, `env_value_disabled` |
| Paths, `std/` check | `std/path.laxi`, `std/path/os_path.laxi`, `std/sys/fs/physical_path.laxi`, `compiler/drive_core/host_path.laxi`, `compiler/resolve/names.laxi` | `PathFlavor`, `OsPath`, `parse_win_prefix`, `std.os.physical_path`, `is_std_path` |
| FS, atomic writes, locks, dirfds | `std/sys/fs.laxi`, `std/sys/fs/lock.laxi`, `std/os/fd/dir.laxi` | `std.sys.Fs`, `write_atomic`, `Fs.Lock`, `DirFd`, `BorrowedDirFd` |
| Errno, I/O errors | `std/os.laxi`, `std/os/errno.laxi`, `std/sys.laxi`, `std/sys/pal/win/host.laxi`, `std/sys/pal/win/fs/convert.laxi` | `std.os.Errno`, `IoError`, `IoKind`, `io_of`, `win32_error_to_errno`, `win_ntstatus_to_errno` |
| Git, manifests, mirrors | `pkg/git/`, `compiler/drive/pkg_git/`, `compiler/drive_core/workspace/` | `pkg_name_fault`, `win_reserved_device`, `manifest.laxi`, `pkg_mount.laxi` |
| Targets, toolchain, linker | `compiler/drive_core/target.laxi`, `compiler/drive_core/link_policy.laxi`, `compiler/drive_core/toolchain/` | `Target`, `LinkLld`, `link_elf_lld` |
| C probe, Clang | `compiler/emit/cc/probe.laxi`, `compiler/emit/cc_digest.laxi`, `compiler/emit/native.laxi`, `compiler/emit/link_proof/prove.laxi` | `probe_cc`, `emit_cc_digest`, `native_cc_env`, `prove_native_inputs` |
| Codecs, URLs, HTML | `std/bind/`, `compiler/codec/`, `std/enc/`, `std/url/`, `pkg/html/` | `bind.Pack`, hex/base64/percent, `html.Html`, `html.Buffer` |
| Untrusted-key maps | `std/btree/`, `std/map/secure.laxi` | `std.BTreeMap`, `std.BTreeSet`, `std.SecureMap` |
| CLI, print, lint, rewrite | `std/cli/`, `compiler/drive/cli_parse.laxi`, `compiler/print/`, `compiler/lint/`, `compiler/rewrite/` | `cli.Command`, `VERB_SPECS` |

## PR review checklist

Judge design first. Leave mechanical syntax, formatting, and visibility to `laxi check`, `laxi lint`, `laxi rewrite`, and CI ratchets (not line-count rules).

1. **New cache/domain?** Reuses `Stage<R>`, `store_v2`, or an existing pruned cache (no new sidecar or `*_DOMAIN`)?
2. **New hash/key?** Uses the digest/envelope owner; full 256-bit, framed, tagged, order-honest, `stat`-free, non-zero; version bumped on input changes?
3. **Duplicate or workaround?** Reuses/extends the canonical owner (fixing roots) instead of copying, mirroring a pass, or force-merging?
4. **New/changed `pub` API?** Minimal (no test-only exports, internal `pub` widening, or compat shims; old path deleted with its last caller), matches [`style.md`](style.md), honest `needs`/`fails`/`///`?
5. **New env var/flag/bypass?** Justified (no hidden bypass or unimplemented `--help` flag), `LAXI_*`, via `compiler/drive_core/host.laxi`, in `verdicts.laxi` / `VERB_SPECS`?
6. **Correctness, proof, rent?** Zero soundness bugs or in-diff defects; complexity pays rent; tests (plus LLVM/parser/runtime outside judges) cover it; non-trivial `perf` shows a measured before/after win?
