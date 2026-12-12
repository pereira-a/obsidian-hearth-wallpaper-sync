# Omarchy Obsidian Hearth Wallpaper Sync

![Demo](demo.gif)

An Omarchy **service plugin** that keeps the Obsidian
[Hearth](https://github.com/ondreu/Hearth) plugin's background in sync with the
current Omarchy wallpaper. When the wallpaper changes (`omarchy theme set`, a
background cycle, `omarchy theme bg next`), Hearth's background is pointed at
the new wallpaper live — no Obsidian restart and nothing copied into the vault.

## Install

From the Omarchy plugin marketplace:

```sh
omarchy plugin add <git-url> --enable
```

`omarchy plugin add` clones the repo and `--enable` writes its id into
`~/.config/omarchy/shell.json` so the service starts with the shell.

For a local checkout, place the repo inside `~/.config/omarchy/plugins/`
(copy it or symlink it), then enable it by id:

```sh
omarchy plugin enable io.github.pereira-a.obsidian-hearth-wallpaper-sync
```

## Usage

There is nothing to configure. Once enabled, the service keeps Hearth's
background in sync automatically. It syncs every vault it finds and updates
per-dashboard overrides, with no flags to set.

You can force a re-sync or inspect the last run from a terminal:

```sh
omarchy-shell io.github.pereira-a.obsidian-hearth-wallpaper-sync resync
omarchy-shell io.github.pereira-a.obsidian-hearth-wallpaper-sync status
```

`status` reports the last resolved wallpaper, its kind, the last error (if
any), and the vaults that were synced.

## What it modifies

Only `hearth/data.json` inside each vault, and only these fields:

- `backgroundKind` → `"image"` or `"video"`
- `backgroundValue` → a `file://` URL pointing at the canonical wallpaper path
- for each entry in `dashboards` whose `background.kind` is already `image` or
  `video`: that entry's `background.kind` and `background.value`

All other keys are preserved. Unknown keys are kept intact and the file is
re-serialized (pretty-printed).

## Backups

Before the first write to a vault, its original `data.json` is copied to:

```
~/.local/state/omarchy/hearth-wallpaper-sync/backups/<vault-path>-<hash>.data.json
```

The backup is written once and never overwritten. Restore it if you want to
revert.

## Removal

```sh
omarchy plugin disable io.github.pereira-a.obsidian-hearth-wallpaper-sync
omarchy plugin remove io.github.pereira-a.obsidian-hearth-wallpaper-sync
```

After removal, `data.json` keeps the last `file://` URL, so the background
stays on that wallpaper file until it no longer exists. Restore the pre-sync
state from the backup under `~/.local/state/omarchy/hearth-wallpaper-sync/backups/`
if you want it back.

## License

MIT — see [LICENSE](LICENSE).
