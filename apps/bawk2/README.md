# bawk2

POSIX `awk` interpreter written in pure Laxi with typed register bytecode, explicit string-pool ownership, and `pkg/regex`-backed POSIX ERE matching.

## Build and run

```sh
laxi build bawk2.main -o target/bawk
./target/bawk [-F fs] [-v var=value] [-f progfile | -e prog | 'prog'] [--posix] [-safe] [--version] [file ...]
```

## Tests

```sh
laxi check apps/bawk2/
laxi test apps/bawk2/
```