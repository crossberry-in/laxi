# LAXI

### A modern systems programming language and compiler

LAXI is a systems programming language project focused on compiler correctness, ownership analysis, proof-based verification, runtime performance, and portable native execution.

This repository contains the LAXI compiler, standard library, runtime, packages, developer tools, documentation, applications, and benchmarks.

<p align="center">
  <strong>Compiler · Ownership · Verification · Runtime · Packages</strong>
</p>

---

## Overview

LAXI is built around a structured compilation pipeline and explicit correctness checks. Its development focuses on:

- Static ownership and borrowing analysis.
- Intermediate representation (BIR) verification.
- Control-flow and SSA validation.
- Runtime memory management and synchronization.
- Native code generation and ABI consistency.
- Package and workspace management.
- Persistent storage infrastructure.
- Reproducible performance measurement.

## Core components

### Compiler

The compiler provides workflows for source analysis, compilation, execution, testing, and development. Documented command areas include:

| Command | Purpose |
| --- | --- |
| `new` | Create projects |
| `load` | Load project information |
| `check` | Validate source code |
| `lint` | Inspect code quality |
| `test` | Run tests |
| `bench` | Run benchmarks |
| `show` | Display compiler or project information |
| `build` | Build programs |
| `run` | Execute programs |
| `profile` | Inspect performance |
| `pkg` | Package operations |
| `cache` | Cache management |
| `toolchain` | Toolchain management |
| `update` | Update workflows |
| `lsp` | Language-server functionality |

See [compiler/README.md](compiler/README.md) and the command documentation for exact options.

### Ownership analysis

The ownership checker diagnoses issues involving moved values, borrowing and loans, call-related loans, escaping references, worker captures, and related ownership violations.

Ownership analysis is actively developed. It should not be interpreted as a complete formal proof of memory safety.

### BIR verification

The compiler includes a layered BIR verifier. Documented verification areas include:

- Control-flow graph validation and dominator analysis.
- SSA definition validation.
- Structural and type checks.
- Bounds and arithmetic proof checks.
- Verification memoization.

The verifier is intended to detect invalid intermediate representations before later compilation stages.

### Runtime and standard library

The runtime includes buffer allocation, synchronization primitives, work-stealing task scheduling, filesystem operations, and platform-specific runtime paths.

The native scheduler uses a work-stealing design based on Chase–Lev deque concepts. Runtime allocation includes size-class caching and configurable diagnostic options.

### Native code generation

A shared type-layout implementation provides a common basis for type sizes, alignments, field offsets, pointer widths, ABI classification, and LLVM type representation.

Native compilation also includes object caching and compiler-input tracking.

### Storage

The `compiler/store_v2` subsystem includes a write-ahead logging implementation with checksummed, predecessor-linked frames and commit tracking through HEAD.

### Packages

The repository includes packages covering areas such as core functionality, HTTP, TLS, SQLite, verification, UI, and cryptography. Consult each package's README for its current API and maturity.

## Repository structure

```text
laxi/
├── .github/
│   └── workflows/
├── apps/
├── bench/
├── compiler/
│   ├── own/
│   ├── prove/
│   ├── query/
│   ├── store_v2/
│   ├── drive/
│   ├── codegen/
│   └── emit/
├── docs/
│   └── guide/
├── pkg/
│   ├── core/
│   ├── http/
│   ├── tls/
│   ├── ui/
│   ├── bsqlite/
│   └── verify/
├── std/
│   ├── crypto/
│   ├── rt/
│   └── sys/
├── tools/
├── package.laxi
└── workspace.laxi
```

This is a representative directory map, not an exhaustive listing.

## Getting started

### Clone

```bash
git clone https://github.com/crossberry-in/laxi.git
cd laxi
```

### First program

`runout()` is LAXI's standard output function: it shows any value and
adds a newline. In a project created with `laxi new hello`, `main.laxi`
can be as small as:

```laxi
namespace hello

pub fn main() needs { std.sys.Stdio } {
    std.runout("Hello, World!")
    std.runout(123)
    let name = "LAXI"
    std.runout(name)
    std.runout(10 + 20)
}
```

Output:

```text
Hello, World!
123
LAXI
30
```

Strings, integers, floats, booleans, variables, expressions and any type
with a `std.Show` implementation print the same way; several values on
one line go in one interpolated string, as in `std.runout("$a and $b")`.
`main` declares `needs { std.sys.Stdio }` because printing is an effect,
and `runout` itself never fails — a failed write is dropped. Use
`std.sys.Stdio.write_out(bytes)?` when you need raw bytes or handled
write errors, and `std.sys.Stdio.eprintln(s)` for standard error.

### Read the documentation

Recommended starting points:

- [Compiler overview](compiler/README.md)
- [Package guide](docs/guide/packages.md)
- [Effects guide](docs/guide/effects.md)
- [Performance guide](docs/guide/perf.md)
- [Compilation targets](docs/targets.md)
- [Language defaults](docs/laxi-defaults.md)
- [Compiler invariants](docs/invariants.md)
- [Coding style](docs/style.md)
- [Release process](docs/releasing.md)

### Build and test

Follow the installation, build, and test instructions documented for the compiler version you are using. The exact commands and supported targets may change during development; consult the repository documentation rather than assuming a command is available in every release.

## Development principles

1. Correctness before optimization.
2. Explicit ownership and effects.
3. Verifiable intermediate representations.
4. Consistent ABI and type layouts.
5. Measurable runtime performance.
6. Reproducible builds.
7. Clear package boundaries.
8. Transparent security limitations.

## Security

Security-sensitive components require independent review before production use. Important limitations documented by this repository include:

- Ownership checking does not guarantee that every unsafe program is rejected.
- Cryptographic implementations have not completed an independent security audit.
- The TLS implementation is not recommended for production pending independent audit.
- `std.Map` uses predictable hashing; use `std.SecureMap` for untrusted keys.
- Enabling FFI does not create a sandbox; native code runs with process privileges.
- Runtime traps may bypass deferred cleanup. Do not rely only on `defer` to wipe secrets.

Read [SECURITY.md](.github/SECURITY.md) for security reporting guidance and the security documentation for component-specific limitations.

## Performance and benchmarks

LAXI includes benchmark infrastructure for compiler and runtime measurements. Useful benchmark reports should include:

- Reproducible workloads and correctness checks.
- Multiple measurement runs.
- Median and average measurements.
- Platform and toolchain information.
- A clearly identified baseline.

Benchmark results are workload- and environment-dependent. Do not treat a single result as a universal performance claim.

## Contributing

Contributions are welcome. Before submitting changes:

1. Read the coding conventions and compiler invariants.
2. Add or update tests for behavior changes.
3. Run the relevant validation workflow.
4. Document known limitations.
5. Avoid describing unverified functionality as complete.

## Project status

LAXI is under active development. Compiler behavior, package APIs, and target support may evolve. Check the current source, documentation, and release notes before relying on a feature in production.

## Repository

- **Source:** https://github.com/crossberry-in/laxi
- **Issues:** https://github.com/crossberry-in/laxi/issues

## License

See the repository's [LICENSE](LICENSE) file for the applicable license and terms.

---

<p align="center">
  <strong>LAXI</strong><br>
  Building reliable systems through compiler engineering.
</p>


## CLI commands

The compiler driver executable is named `laxi`. The command parser defines the following subcommands.

### Help and version

```bash
laxi --help
laxi --help-all
laxi --version
laxi <command> -h
```

### Project and source commands

```bash
laxi new [PATH] [--name PKG] [--lib | --workspace]
laxi load [--stage-only] DIR
laxi check [PATH|SYM...]
laxi lint [--fix [--dry-run]] [--dead] [NAME|FILE...]
laxi show [--sig | --docs | --callers | --expanded] SYM...
laxi map [PATH|GLOB...] [--sig] [--docs] [--deps] [--hotspots] [--smells]
laxi guide [topic|list]
laxi rewrite --list
```

### Build and execution

```bash
laxi build [ENTRY] [-o OUT] [--dev | --release]
laxi build [ENTRY] --target TRIPLE
laxi build [ENTRY] --emit exe
laxi run [ENTRY | FILE.laxi] [-- ARGS...]
```

Build options also include optimization levels (`--opt`), LTO (`--lto`), PGO (`--pgo`), symbols, sanitizers, and target selection. Check `laxi build -h` for the full version-specific syntax.

### Tests and benchmarks

```bash
laxi test [TARGET...]
laxi test --list
laxi test --failed
laxi test --last
laxi test --release
laxi test --engine vm
laxi bench [FILE|DIR|NAME...]
laxi bench --samples 20
```

Test options include filtering (`-k`), tags, fail-fast, sanitizers, fuzzing, replay, timeouts, and output controls. Benchmark options include sample count, warmup duration, comparison references, and saving results.

### Profiling

```bash
laxi profile [ENTRY|TARGET...]
laxi profile --sample
laxi profile --alloc
laxi profile --heap-live
laxi profile --asm
```

### Packages, cache, and toolchains

```bash
laxi pkg add PACKAGE
laxi pkg remove PACKAGE
laxi pkg update
laxi pkg lock
laxi pkg fetch
laxi pkg why PACKAGE
laxi pkg info PACKAGE
laxi pkg search QUERY

laxi cache prune [--max-gb N] [--dry-run]

laxi toolchain install VERSION
laxi toolchain list
laxi toolchain default VERSION
laxi toolchain use VERSION

laxi update [--check] [--offline]
```

### Language server

```bash
laxi lsp
laxi lsp --stdio
```

### Global options

The CLI supports global options including:

- `--db DIR` — select the project database.
- `--slot NAME` — select a store slot.
- `--store-branch NAME` — select a store branch where supported.
- `--json` or `--format=json` — request JSON output for supported commands.
- `--color WHEN` / `--no-color` — control colored output.
- `--frozen` — disable workspace changes where supported.
- `--read-only-store` — open the store read-only.
- `--self-profile` / `--self-profile-json` — report command timing.
- `--all-errors` — request expanded diagnostics.

Not every global option applies to every command. Use `laxi <command> -h` to see the accepted options for that command.
