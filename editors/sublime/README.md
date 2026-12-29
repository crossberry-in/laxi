# Laxi for Sublime Text

Syntax highlighting (`source.laxi`) for `.laxi` files in Sublime Text (and TextMate), generated from [`editors/textmate/laxi.tmLanguage.json`](../textmate/laxi.tmLanguage.json) as a legacy `.tmLanguage` XML plist with `fileTypes: ["laxi"]`.

Language server support (`laxi lsp`) is planned for a follow-up release; this directory provides syntax highlighting only.

## Install

Copy or symlink `laxi.tmLanguage` into your Sublime Text `Packages/User/` folder:

- **macOS:** `~/Library/Application Support/Sublime Text/Packages/User/`
- **Linux:** `~/.config/sublime-text/Packages/User/`
- **Windows:** `%APPDATA%\Sublime Text\Packages\User\`

For example, from the repository root on macOS:

```sh
mkdir -p "$HOME/Library/Application Support/Sublime Text/Packages/User"
ln -sf "$(pwd)/editors/sublime/laxi.tmLanguage" \
  "$HOME/Library/Application Support/Sublime Text/Packages/User/Laxi.tmLanguage"
```

Open any `.laxi` file and Sublime Text selects **Laxi** automatically.

## Regenerating

`editors/textmate/laxi.tmLanguage.json` is the single authoring copy. Whenever you edit it, regenerate `editors/sublime/laxi.tmLanguage` (dropping `$schema` and inserting `fileTypes: ["laxi"]` after `scopeName`) and verify with `laxi test -k 'editor drift' compiler/syntax/editor_drift_tests.laxi` (and `plutil -lint editors/sublime/laxi.tmLanguage` on macOS):

```sh
python3 -c '
import json, plistlib
src = json.load(open("editors/textmate/laxi.tmLanguage.json", encoding="utf-8"))
out = {}
for k, v in src.items():
    if k == "$schema": continue
    out[k] = v
    if k == "scopeName": out["fileTypes"] = ["laxi"]
open("editors/sublime/laxi.tmLanguage", "wb").write(plistlib.dumps(out, fmt=plistlib.FMT_XML, sort_keys=False))
'
```
