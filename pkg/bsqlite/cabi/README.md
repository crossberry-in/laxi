# bsqlite.cabi

Exported C and WebAssembly ABI entry points (`bsqlite_*` functions and `BSQLITE_*` constants)
over pure `pkg/bsqlite`.

Separating these `@export` cdylib roots from `pkg/bsqlite` lets pure-Laxi packages import
`bsqlite` and `sql.sqlite` without FFI authority, callback allowlists, or non-entry
`provide { std.sys.SystemFs }` blocks.

```sh
laxi check pkg/bsqlite/cabi/
laxi test pkg/bsqlite/cabi/
laxi build bsqlite.cabi --cdylib --release --emit-header laxi_sqlite.h -o libbsqlite.so
```
