# ui.tokens

Zero-C, zero-FFI shared UI tokens, key vocabulary, cell-lane layout constants, whole-cell `Area`, and grapheme-aware text wrapping/truncation (`namespace ui.tokens`; `caps: []`). Shared across `pkg/ui`, `pkg/terminal`, and `pkg/tui`.

## Key files

- `package.laxi` — package manifest
- `keys.laxi` - shared `KEY_*` and `MOD_*` tables
- `cell_bits.laxi`, `area.laxi` — packed 16-byte terminal cell-lane constants, SGR/color bits, and whole-cell `Area`
- `kitty.laxi` - shared Kitty Unicode placeholder (`KITTY_PLACEHOLDER`), `KITTY_DIACRITIC_COUNT`, and 297-entry diacritic lookup (`kitty_diacritic_index`)
- `pt64.laxi` — signed fixed-point `1/64` pt `Pt64` coordinates and dimensions
- `theme.laxi`, `spec.laxi` - surface/ink roles, `TokColor` and `FontSlot`, flat design-scale
  constants, and WCAG 2.1 contrast helpers
- `bidi.laxi`, `measure.laxi`, `text.laxi`, `rich_text.laxi` — UAX #9 bidi classes, cluster-boundary truncation, grapheme/width-aware wrapping, and `Pt64` rich-text layout
- `*_tests.laxi` — unit tests (`pt64_tests.laxi`, `rich_text_tests.laxi`, `spec_tests.laxi`, `text_tests.laxi`, `theme_tests.laxi`, `tokens_tests.laxi`)

## Check & test

```sh
laxi check pkg/ui/tokens/
laxi test pkg/ui/tokens/
```
