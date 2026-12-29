# ui.handoff

Pure, zero-FFI versioned state-record codec (`BUI1` framing) and resident motion-sample handoff (`namespace ui.handoff`; `caps: []`). Only reloadable application data crosses the codec; the host keeps windows, documents, input sessions, and motion tracks alive across images.

## Key files

- `package.laxi` — package manifest
- `contract.laxi` — public `Writer`, `Reader`, `Buf`, `Value`, `DecodeError`, `MorphSnapshot`, and `resume` API
- `handoff.laxi` — framing offsets, kind widths, and field-walk codec internals
- `handoff_tests.laxi` — unit tests

## Check & test

```sh
laxi check pkg/ui/handoff/
laxi test pkg/ui/handoff/
```
