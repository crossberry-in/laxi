# ui.authority

Pure, zero-FFI kernel for synchronous control lifetimes, displayed input routes, and request admission (`namespace ui.authority`; `caps: []`). Keeps resident input addresses independent of declaration order and code images across windows and frames.

## Key files

- `package.laxi` — package manifest
- `contract.laxi` — public contract types (`ControlRegistry`, `DisplayedLatch`, `Owner`, `Target`, `Right`, `Ticket`, `RouteTable`)
- `authority.laxi` — `Registry` and `Pipeline` state backing owner lifetimes and request tickets
- `picking.laxi` — region picking (`pick_region`, `pick_region_below`), control/field lookup, and `check_right`
- `authority_tests.laxi` — unit tests

## Check & test

```sh
laxi check pkg/ui/authority/
laxi test pkg/ui/authority/
```
