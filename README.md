LAXI

A modern systems programming language and compiler

LAXI is a systems programming language project focused on compiler correctness, ownership analysis, proof-based verification, runtime performance, and portable native execution.

The repository contains the LAXI compiler, standard library, runtime, package ecosystem, developer tools, documentation, and benchmarks.

<p align="center">
  <strong>Compiler · Ownership · Verification · Runtime · Packages</strong>
</p>---

Overview

LAXI is designed around a structured compilation pipeline and explicit correctness checks.

Its development focuses on:

- Static ownership and borrowing analysis.
- Intermediate representation verification.
- Control-flow and SSA validation.
- Runtime memory management.
- Native code generation.
- Package and workspace management.
- Persistent storage and database infrastructure.
- Performance measurement and optimization.

Core Features

1. Compiler

The compiler provides a unified toolchain for source analysis, compilation, execution, and development workflows.

Current documented command areas include:

- "new" — create projects.
- "load" — load project information.
- "check" — validate source code.
- "lint" — inspect code quality.
- "test" — run tests.
- "bench" — run benchmarks.
- "build" — build programs.
- "run" — execute programs.
- "profile" — inspect performance.
- "pkg" — package operations.
- "cache" — cache management.
- "toolchain" — toolchain management.
- "lsp" — language-server functionality.

Consult the compiler documentation for exact options and supported workflows.

2. Ownership System

LAXI includes a static ownership checker designed to diagnose issues involving:

- Moved values.
- Borrowing and loans.
- Call-related loans.
- Escaping references.
- Worker captures.
- Ownership violations.

The ownership system is actively developed. Its current checks should not be interpreted as a complete formal proof of memory safety.

3. BIR Verification

The compiler includes a layered BIR verification system.

Documented verification areas include:

- Control-flow graph validation.
- Dominator-tree analysis.
- SSA definition validation.
- Type and structural checks.
- Bounds and arithmetic proof checks.
- Verification memoization.

The verifier is designed to detect invalid intermediate representations before later compilation stages.

4. Runtime

The standard runtime includes infrastructure for:

- Buffer allocation and management.
- Synchronization primitives.
- Work-stealing task scheduling.
- Filesystem operations.
- Memory allocation optimization.
- Platform-specific runtime paths.

The native scheduler uses a work-stealing design with Chase–Lev deque concepts.

5. Native Code Generation

LAXI contains a native code-generation pipeline with shared type-layout information.

The layout implementation provides a common basis for:

- Type sizes and alignments.
- Field offsets.
- Pointer widths.
- ABI classification.
- LLVM type representation.
- Runtime and projection consistency.

Native compilation also includes object caching and compiler-input tracking.

6. Storage

The "store_v2" subsystem includes a write-ahead logging implementation.

Its documented design includes:

- Checksummed frames.
- Predecessor-linked records.
- Commit tracking through HEAD.
- Staging and committed extents.

7. Standard Library and Packages

The repository contains standard-library modules and separately organized packages.

Examples of documented areas:

- Core functionality.
- HTTP.
- TLS.
- SQLite.
- Verification.
- UI.
- Cryptography.

---

Repository Structure

laxi/
├── .github/
│   └── workflows/
│
├── apps/
│
├── bench/
│
├── compiler/
│   ├── own/
│   ├── prove/
│   ├── query/
│   ├── store_v2/
│   ├── drive/
│   ├── codegen/
│   └── emit/
│
├── docs/
│   ├── guide/
│   ├── invariants.md
│   ├── targets.md
│   ├── style.md
│   └── releasing.md
│
├── pkg/
│   ├── core/
│   ├── http/
│   ├── tls/
│   ├── ui/
│   ├── bsqlite/
│   └── verify/
│
├── std/
│   ├── crypto/
│   ├── rt/
│   └── sys/
│
├── tools/
│
├── package.laxi
└── workspace.laxi

This is a representative directory map, not an exhaustive listing.

---

Getting Started

Clone the repository

git clone https://github.com/crossberry-in/laxi.git
cd laxi

Read the documentation

Start with:

- "compiler/README.md"
- "docs/guide/packages.md"
- "docs/guide/effects.md"
- "docs/guide/perf.md"
- "docs/targets.md"
- "docs/invariants.md"

Build and test

Use the repository's current installation and build instructions:

docs/

Refer to the documented compiler installation workflow before running build or test commands. Exact command-line options may vary by compiler version.

---

Development Principles

LAXI development follows these principles:

1. Correctness before optimization.
2. Explicit ownership and effects.
3. Verifiable intermediate representations.
4. Consistent ABI and type layouts.
5. Measurable runtime performance.
6. Reproducible builds.
7. Clear package boundaries.
8. Documented security limitations.

Security

Security-sensitive components require independent review before production use.

Important limitations documented by this repository:

- Ownership checking is not a guarantee that every unsafe program is rejected.
- Cryptographic implementations require independent security audits.
- The TLS implementation should not be treated as production-ready until its independent audit requirements are satisfied.
- Predictable hashing in "std.Map" is unsuitable for untrusted keys; use "std.SecureMap" where appropriate.
- Enabling FFI does not create a security sandbox.
- Runtime traps may bypass deferred cleanup, so secret wiping must not depend solely on "defer".

Security reports and responsible disclosure guidance are available in ".github/SECURITY.md".

Performance

LAXI includes benchmark infrastructure for measuring compiler and runtime behavior.

Performance work should include:

- Reproducible workloads.
- Correctness checks.
- Multiple measurement runs.
- Median and average measurements.
- Platform and toolchain information.
- Comparisons against a clearly identified baseline.

Benchmark results should not be presented as universal performance claims.

Documentation

Explore the project documentation:

Documentation| Purpose
"docs/targets.md"| Compilation targets
"docs/laxi-defaults.md"| Language and project defaults
"docs/invariants.md"| Compiler invariants
"docs/style.md"| Coding conventions
"docs/guide/packages.md"| Package guide
"docs/guide/effects.md"| Effects guide
"docs/guide/perf.md"| Performance guide
"docs/releasing.md"| Release process

Contributing

Contributions are welcome.

Before submitting changes:

1. Read the coding conventions.
2. Review the compiler invariants.
3. Add or update tests for behavior changes.
4. Run the relevant validation workflow.
5. Document known limitations.
6. Avoid claiming unverified functionality.

Project Status

LAXI is under active development.

Features, compiler behavior, package APIs, and target support may evolve. Check the repository's current source and release information before relying on a feature in production.

Repository

GitHub: https://github.com/crossberry-in/laxi

License

See the repository's "LICENSE" file for the applicable license and terms.

---

<p align="center">
  <strong>LAXI</strong><br/>
  Building reliable systems through compiler engineering.
</p>
