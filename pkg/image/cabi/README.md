# image.cabi

Exported C and WebAssembly ABI entry points over [`pkg/image`](../) (`caps: []`, exported symbol prefix `img_*`).

## Key exports (`abi.laxi`)

- `c_probe` — probe image metadata into a caller-supplied output slice
- `c_normalize` — decode and normalize an image
- `c_root` — ABI root magic tag

## Tests

```sh
laxi check pkg/image/cabi/
laxi test pkg/image/cabi/
```
