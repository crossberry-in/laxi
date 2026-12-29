# Packages and First-Party Libraries

One `package.laxi` per package; `workspace.laxi` groups members. `laxi show`/`map` cover `std`, workspace members and added packages. Before writing any reusable helper, run `laxi pkg search [QUERY...]` (offline) and preview with `laxi pkg add NAME --dry-run` (`pkg info` reads `package.lock`/workspace only).

## Manifest (`package.laxi`)

```laxi
Package {
    name: "app"
    entry: "app.main" // `laxi run` starts this
    deps: [
        Dep { name: "regex", source: .Laxi }
        Dep { name: "http", source: .Laxi, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
    ]
    test_deps: [Dep { name: "verify", source: .Laxi }]
    grants: [
        Grant { via: ["http", "schedule"], caps: [.Clock] }
        Grant { via: ["http", "tls"], caps: [.Fs] }
        Grant { via: ["http", "tls.io"], caps: [.Fs, .Net] }
    ]
}
```

Only `name` is required: <=128 ASCII letters, digits, `_`, `-`, `.`; each segment starts with a letter or `_` (not `_` or a Windows device name; fetched: `[a-z][a-z0-9_]*`).

- **Programs & scripts:** each `pub fn main()` is a program (`laxi run app.tools.main`); `entry` is default (other `main`s can't `provide { std.Unsafe }`). `laxi run script.laxi -- args` runs an isolated `std`-only script (`std` needs `std-store`, no `pkg/` deps; inside a package without `src:`, give it a `namespace`, `unloaded`, or its own `package.laxi`). A member in `deps` can't `provide { std.sys.Host }` in `main` or carry `needs` in a binary-entry `main` unless at `.` or its `name` equals or is the longest dot-segment prefix of root `package.laxi`'s `entry` (no `-` to `_` folding); its `entry` is only a default.
- **Sources:** `.Laxi` fetches at your compiler's `vX.Y.Z` tag. `.Path { path: "../shared" }` names a workspace folder relative to this package; without `source`, find the member by name. `.Git { url, tag | branch | rev, path? }` names a repository (`path` picks a subfolder). `package.lock` pins contents.
- **Capabilities:** `caps` limits host access to `.Fs .Net .Process .Env .Stdio .Tty .Clock .Random .Db .Scheduler`, or `[]` for none (omitted: all locally, none when fetched). `std.perf.now_ns()` needs no `.Clock`, and `dbg` needs no `.Stdio`. `caps` bounds what the package may `provide`, what its `main`s may need, and what you grant to deps. Tests also get `test_caps`. For a workspace dep, your `caps` and its `Dep.caps` must both cover what it declares and passes on (`test_caps` count in `test_deps`).
- **Set `caps` on every workspace member to limit it** (omitted allows all even if `Dep.caps` is `[]`). `caps` does not block caller-passed `needs { std.sys.Env }`.
- **Downloaded packages are checked too.** `laxi check` refuses functions needing ungranted access. A direct dep gets at most `Dep { caps }`, narrowed by its own `caps`. A transitive dep needing access needs a `Grant` whose `via` starts at your direct dep. `laxi pkg add` prints missing flags and `Grant`s without editing files: add `Grant`s first, then re-run with the printed flags (or add `Dep` + `Grant`s, then `laxi pkg lock`). A direct dep can't also have a `Grant`.
- **`grants`** go in `workspace.laxi`, or standalone `package.laxi`. Keep one `Grant` per target (last name in `via`), merge `caps`, `allow_ffi` and `allow_callbacks`, and root `via` in `deps` outside tests; `via` only covers missing `caps` on its final parent and `allow_ffi` along that chain. Fetched `grants` are ignored and their `test_deps` aren't fetched.
- **C code** needs `ffi`, `allow_ffi` or `allow_callbacks`: see `laxi guide ffi`.
- **Windows:** PE `VERSIONINFO` uses `name` and SemVer `version` (parts `<= 65535`). Optional `windows: Windows { icon, product, description, company, copyright }` needs no `ffi` or `rc.exe`: strings (non-empty, `<= 512` UTF-16 units) map to `ProductName`, `FileDescription`, `CompanyName`, `LegalCopyright`; `icon` is a package-relative `.ico` (`<= 64` images, 4 MiB, group 1).
- **Other fields:** `trust`, `version`, `src`, `batches`, `unloaded`, and `toolchain` (standalone). A name can't be in both `deps` and `test_deps`.

## Workspace and tests

```laxi
Workspace { members: ["app", "pkg/*"] }
```

`members` is required (`pkg/*` is one level, `pkg/**` all). Optional: `grants`, `toolchain` (below), `default` (no effect yet). Commands cover every member unless you name what to check or test. Start: `laxi new [PATH]` (`--lib`, `--workspace`), then `laxi test` / `laxi build app.main -o ./demo`.

Put tests in a sibling `foo_tests.laxi` (`*_spec.laxi`, `tests.laxi` and inline `test` also work). Without `batches`, test files get their own batch (skipped by builds). With it, add `Batch { name: "tests", marks: [.Test, .Leaf], include: [...], exclude: [...] }` (first match wins; paths from workspace or package root; `*` crosses subfolders).

## `laxi pkg`

```sh
laxi pkg search [QUERY...] # offline catalog (omit for all)
laxi pkg add csv # first-party (--dry-run previews)
laxi pkg add github:owner/repo@v1.0.0 # tag or 40/64-hex SHA
laxi pkg add ../local-lib # workspace member
laxi pkg remove NAME [--test] [--dry-run] # prunes grants
laxi pkg update [NAME] [--dry-run] [--offline]
laxi pkg lock [--offline]
laxi pkg fetch [--offline]
laxi pkg why NAME
laxi pkg info NAME # package.lock/workspace only
```

`add` also takes `--name`, `--test`, `--path`, `--hash`, `--caps`, `--allow-ffi`, `--allow-callback IDENT`, `--dry-run` and `--offline`; a Git URL takes one of `--tag`, `--branch` or `--rev`.

`.Laxi` pins the release tag (`csv@ref`, `--tag`/`--branch`/`--rev` refused). Between releases, pin direct deps to a full lowercase SHA via `.Git { url: "https://github.com/crossberry-in/laxi.git", rev: "SHA", path: "pkg/http" }` (keeping `caps`/`grants`), then `laxi pkg lock`; siblings follow.

**Publishing:** no central registry. Run `laxi new mylib --lib`, push to Git and tag (`git tag v0.1.0 && git push --tags`). Others add `github:owner/mylib@v0.1.0` (`--path` for a subfolder). Put programs like examples in their own workspace member. A `main` in the library package needs its access granted wherever fetched, and one providing a host layer like `std.tasks.PoolTasks` is refused there.

## Compiler version

`toolchain: "X.Y.Z"` pins the compiler (no `v`; if too old, the error names the oldest allowed). Put it in `workspace.laxi`, or standalone `package.laxi`. `laxi` searches upward, switches before loading, and prompts before downloading.

```sh
laxi toolchain use X.Y.Z      # write the pin
laxi toolchain install X.Y.Z  # download a version
laxi toolchain default X.Y.Z  # point ~/.laxi/bin/laxi at an installed version
laxi toolchain list           # * marks the version you're running
```

`LAXI_TOOLCHAIN=X.Y.Z` overrides the pin; `LAXI_TOOLCHAIN=local` ignores it. `LAXI_TOOLCHAIN_AUTO=1` skips asking, even with no terminal. Otherwise it fails without a terminal, in CI, or under agents; `=0`, `LAXI_OFFLINE=1`, `--offline` and `--frozen` always refuse. Downloads and `default` don't work on Windows yet: [install each version yourself](../releasing.md#use-a-release-in-another-repository).

Laxi's own packages lock to `refs/tags/vX.Y.Z`, so run `laxi pkg update` after changing `X.Y.Z`.

## Environment variables

- `LAXI_TOOLCHAIN_REPO=owner/repo`: GitHub repo for compilers and Laxi's own packages (default `crossberry-in/laxi`). If unset, compiler downloads try `LAXI_RELEASE_REPO`.
- `LAXI_PKG_OFFICIAL_REPO`: overrides the official repo URL, keeping the `.Laxi` release tag. Use `https://` or a clone's full path.
- `LAXI_PKG_CACHE`: package cache (outside checkout); default `~/.cache/laxi/v1/pkgs` (`%LOCALAPPDATA%\laxi\cache\v1\pkgs` on Windows).
- `LAXI_PKG_ALLOW_LOCAL=1`: for testing, lets fetched packages depend on local `file://` repos. Your own `deps` never need it.
- `LAXI_STD_STORE`: precompiled `std` (default: `std-store` beside `laxi`). `0`, lowercase `off`/`none`, or blank disables it until unset or set to a path: with local `std/package.laxi`, matching POSIX `build`/`run` stages `std/` instead; elsewhere (and for single-file `laxi run`), there is no `std` fallback. Paths are ignored on version switch; off values stay set.

Keep these set for `check`/`test`/`build` too. Private GitHub repos: `gh auth login` and `gh auth setup-git`.

See also: `laxi guide std`, `laxi guide language`, `laxi guide ui`. This list is [`pkg/README.md`](../../pkg/README.md):

<!-- include: pkg/README.md -->
