# ui.doc

Pure, zero-FFI committed UTF-8 document shared by independent editor sessions (`namespace ui.doc`; `caps: []`). Marked text, fonts, hit testing, and OS editing policies live outside this package.

## Key files

- `package.laxi` — package manifest
- `contract.laxi` — public `Document`, `EditorSession`, `Selection`, `ByteSpan`, `Edge`, `Edit`, `EditDelta`, `HistoryLimit`, and `remap_span` API
- `doc.laxi` — committed splice storage and undo/redo replay internals
- `limit.laxi` - grapheme-safe `LengthLimit` and `LengthLimit.Unit` helpers
- `doc_tests.laxi`, `limit_tests.laxi` - unit and property tests

## Check & test

```sh
laxi check pkg/ui/doc/
laxi test pkg/ui/doc/
```
