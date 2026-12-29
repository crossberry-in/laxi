# pool

Generic, bounded, linear-safe resource pools (`Pool` and `KeyedPool`) with LIFO idle reuse, idle TTL and max-lifetime expiration, linear checkout tickets, and empty-bucket pruning. Pure Laxi with no FFI and no capabilities (`caps: []`).

## Files

- `pool.laxi` — single-key `Pool`
- `keyed.laxi` — multi-key `KeyedPool`
- `types.laxi` — shared configuration and ticket types

## Tests

```sh
laxi check pkg/pool/
laxi test pkg/pool/
```
