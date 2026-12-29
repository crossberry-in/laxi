# core

Relocatable workspace member (`namespace laxi_core`) providing shared value types and content-addressed helpers for assets, snapshots, caching, identity, and queries. Consumers can mount this directory under any name.

## Files

- `assets.laxi` — relative UTF-8 asset paths and namespace path mapping
- `cache.laxi`, `store.laxi` — content-addressed digests and storage helpers
- `identity.laxi`, `query.laxi`, `snapshot.laxi` — identifiers, queries, and snapshot records

## Tests

```sh
laxi check pkg/core/
laxi test pkg/core/
```
