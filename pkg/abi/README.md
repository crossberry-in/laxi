# abi

`@derive(abi.C, abi.Metal, abi.Wgsl, abi.Hlsl)` layout calculation and prototype/header generation for C11, Metal, WGSL, and HLSL. Pure Laxi (`caps: []`, no C sources).

## Files

- `bridge_derive.laxi`, `crossing.laxi` — derive expansion and ABI crossing checks
- `c_header.laxi`, `c_layout.laxi`, `c_names.laxi`, `c_proto.laxi` — C11 layout, naming, prototypes, and header emission
- `shader_decl.laxi`, `type_spell.laxi` — shader buffer/struct declarations and type spelling

## Tests

```sh
laxi check pkg/abi/
laxi test pkg/abi/
```
