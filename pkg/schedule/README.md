# schedule

Pure-Laxi, zero-allocation, composable retry and repeat schedules with an inline fixed-capacity AST, epoch-stamped state bound into `Driver`, saturating `u64` nanosecond math, deterministic jitter, and no FFI. Only the runners need a capability, `std.sys.Clock`, so the package declares `caps: [.Clock]`.

## Files

- `schedule.laxi` — schedule AST and combinators
- `driver.laxi`, `run.laxi` — epoch-stamped execution driver and runner helpers (`retry`, `retry_if`, `retry_with_hint`, `retry_with`, `retry_with_budget`); `retry_with_budget` charges budget tokens only for `Step.Continue` retries, never the terminal `Step.Done` failure
- `budget.laxi` — zero-allocation inline-atomic `RetryBudget` token bucket borrowed directly by `retry_with_budget`; wrap it in `Shared.new(budget)` when escaping ownership is needed
- `cron.laxi`, `cron/parse.laxi`, `cron/search.laxi`, `math.laxi` — cron schedules and saturating nanosecond math

## Tests

```sh
laxi check pkg/schedule/
laxi test pkg/schedule/
```
