# binfmt

Pure-Laxi readers and writers for native toolchain binary formats (`caps: []`, zero `unsafe`, zero `.copy()`). Every read is bounds-checked and malformed input returns a typed refusal or `None`.

## Files

- `elf64.laxi` — ELF64 and `ar` archives
- `macho64.laxi`, `codesign.laxi` — Mach-O 64 and ad-hoc code signatures
- `pe.laxi` — PE32 / PE32+
- `dwarf_line.laxi` — DWARF line tables
- `x86_isa_scan.laxi` — x86-64 instruction scanning
- `endian.laxi`, `patch.laxi` — endian helpers and binary patching

## Tests

```sh
laxi check pkg/binfmt/
laxi test pkg/binfmt/
```
