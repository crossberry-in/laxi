# System services (`std/sys`)

`std/sys/` holds the standard library's granular capability services (`Fs`, `Net`, `Poll`, `Signals`, `Env`, and others), together with their machine layers, platform PALs, and focused test layers. It is a plain subfolder of `std` with no nested `package.laxi`. The `Process` service itself is declared in sibling `../sys.laxi`, while `process.laxi` provides `SystemProcess` and `Process.Test`. Production (non-test) `.laxi` files keep flat `namespace` headers (`std`, `std.sys`, or `std.rt`), though `dns.laxi`, `shared_rw_map.laxi`, and `uring.laxi` switch between them mid-file; `*_tests.laxi` files may use dedicated test namespaces. `Host` is not a separate service: it is a composite layer bundle in `host.laxi`.

## Subfolders

| Folder | Role |
| --- | --- |
| `fs/` | Host filesystem helpers (`os.laxi`, `stat.laxi`, `tree.laxi`), exposed through the `fs.laxi` facade |
| `host/` | Host directory helpers, exposed through the `host.laxi` facade |
| `pal/watch/` | Recursive filesystem-watch backends: `darwin.laxi`, `linux.laxi`, `linux_guard.laxi`, `windows.laxi`, fronted by the `pal/watch.laxi` facade |
| `pal/win/` | Windows PAL modules: `fs/`, `host/`, `net/`, `kernel`, `paths`, `poll`, `signals`, `tls_roots`, with sibling facades `fs.laxi`, `host.laxi`, and `net.laxi` beside `fs/`, `host/`, and `net/` |
| `poll/` | Readiness-queue backend and in-memory test layer (`poll.laxi` facade) |
| `process/` | Cross-platform child-process spawn and stream-capture entry points (with `.Windows`/`.Wasm` guards and dispatch) alongside the POSIX spawn path (`capture/`, `process.laxi` facade) |
| `signals/` | POSIX signal, SIGPIPE, and Linux TID handling with a test layer (`signals.laxi` facade) |
| `win_process/` | Windows process launch, overlapped pipes, batching, and offline helpers (`argv_env.laxi`, `batch.laxi`, `pipes.laxi`, `read_pipe.laxi`, `run.laxi`, `spawn.laxi`) backing root `win_process.laxi` |

## Top-level modules

- Filesystem: `fs.laxi`
- Networking: `net.laxi`, `dns.laxi`, `ip.laxi`, `socket_addr.laxi`, `unix.laxi`, `tls_roots.laxi`, `darwin_tls_roots.laxi`
- Async and shared I/O: `uring.laxi`, `advise.laxi`, `shared_map.laxi`, `shared_rw_map.laxi`, `timer_heap.laxi`
- Processes and shell: `env.laxi`, `sh.laxi`, `read_pipe.laxi`
- Terminal: `color.laxi`
- Threads: `thread.laxi` (`Threads`, `Thread<T>`, `ThreadId`; backed by `../rt/thread.laxi`, excluded from `Host`)
- Runtime and capabilities: `caps.laxi`, `telemetry.laxi`
- Other top-level services and facades: `host.laxi`, `poll.laxi`, `process.laxi`, `signals.laxi`, `win_process.laxi`

Each root facade fronts the folder of the same name:

- `fs.laxi` fronts `fs/`
- `host.laxi` fronts `host/`
- `poll.laxi` fronts `poll/`
- `process.laxi` fronts `process/`
- `signals.laxi` fronts `signals/`
- `win_process.laxi` fronts `win_process/`

## `read_pipe.laxi` layering

The three `read_pipe.laxi` files are not duplicates (paths relative to `std/sys/`):

- `process/capture/read_pipe.laxi` — defines `ReadPipeChild` and the cross-platform public entry points (`spawn_stdout_raw`, `ReadPipeChild.read_some`, `ReadPipeChild.close`, `ReadPipeChild.abort`, and `run_raw_inherit`), guarding `.Wasm`, dispatching `.Windows` to `win_process/read_pipe.laxi`, and running POSIX inline
- `read_pipe.laxi` — adds `ReadPipeChild.pid`, `ReadPipeChild.read_within`, and POSIX-only `read_fd_within` (`ENOSYS` on Windows and Wasm)
- `win_process/read_pipe.laxi` — holds the private `win_*` Windows helpers, including `win_read_pipe_until` backing `read_within` (note `win_run_raw_inherit` runs with `iocp = 0` rather than IOCP)

## Test layers

`poll/test_layer.laxi` and `signals/test_layer.laxi` provide fake or test layers beside their services. Broader filesystem, environment, and network test and simulation layers live in `std/test/`, `std/sim/fs.laxi`, `std/sim/env.laxi`, and `std/sim/net.laxi`.

## Check

```sh
laxi check std/sys/
laxi test std/sys/process_tests.laxi   # narrow; use --all-reaching std/sys/ for the full folder
```
