# ansi

Pure-Laxi terminal control sequence scanner shared by renderers and the TTY host.

## Key exports (`scan.laxi`)

- `is_control`, `find_control`, `sequence_end` — control-byte detection and escape-sequence boundary scanning
- `Pending`, `Strip`, `strip_into` — incremental sequence stripping into a `std.bytes.Bytes` buffer

## Tests

```sh
laxi check pkg/ansi/
laxi test pkg/ansi/
```
