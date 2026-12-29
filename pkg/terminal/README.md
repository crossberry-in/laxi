# terminal

Terminal cell model, diff frame encoder, streaming input decoder, and synchronous host layer (`namespace terminal`; depends on `ansi` and `ui.tokens`). On macOS and Linux, host wait/wake/winsize live in `std/rt/term_exit/host.laxi` and abnormal-exit cleanup lives in `std/rt/term_exit/` (zero POSIX C); on Windows, `win_console.laxi` calls `kernel32` directly and pairs with `std/rt/term_exit/win_exit.laxi` for abnormal-exit cleanup (zero Windows C).

## Key files

- `cell.laxi`, `grid.laxi`, `draw.laxi`, `subcell.laxi` — packed two-lane 16-byte cell grid, scissor-clipped drawing, and sub-cell glyphs
- `encode.laxi`, `scroll.laxi`, `screen.laxi` — damaged-row diff encoder, scroll-band detection, and persistent `Screen`
- `color_caps.laxi`, `sanitize.laxi` — capability probing/fallback, root ground and palette policy, and escape-sequence sanitizer
- `input.laxi`, `input/` (`escape.laxi`, `replies.laxi`, `stream.laxi`) — streaming input decoder for Kitty keyboard, CSI/SS3, mouse, bracketed paste, and replies
- `host.laxi`, `wake.laxi`, `win_console.laxi` — synchronous `Host` wait/present edge, cross-thread wake pipe, and Win32 Console backend
- [`AGENTS.md`](AGENTS.md) — package working notes and host-mode invariants
- `*_tests.laxi` — unit and conformance tests

## Check & test

```sh
laxi check pkg/terminal/
laxi test pkg/terminal/
```
