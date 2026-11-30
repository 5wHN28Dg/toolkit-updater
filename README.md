# toolkit-updater

A tool to auto update my USB toolkit.

You list what the drive should hold in a manifest that lives **on the drive**.
`toolkit-updater` asks each upstream source for its latest release. When that
differs from what's installed (a different version, or a different expected
hash), it downloads the file into a cache folder, checks its SHA-256, flushes it
to the drive, and only then moves it into place. A failed download or a bad
checksum never touches the file that's already there.

Eject the drive properly after a run anyway: exFAT has no journal, so pulling
it mid-write can still damage whatever was being written. `verify` will find
that. Don't run two copies against the same drive at once.

## Build

Needs Nim 2.4 or newer and OpenSSL to build, and `curl` to run (downloads
go through it; it ships with Linux distributions, macOS and Windows 10+).

```sh
nimble build      # produces ./toolkit-updater
nimble test
```

## Use

```sh
toolkit-updater check  --root:/run/media/$USER/Ventoy   # what has updates (downloads nothing)
toolkit-updater update --root:/run/media/$USER/Ventoy   # install updates
toolkit-updater verify --root:/run/media/$USER/Ventoy   # re-hash installed files
```

`--only:NAME` limits a run to one item. `--force` ignores `check_every_hours`.
Set `GITHUB_TOKEN` if you hit GitHub's anonymous rate limit (60 requests an
hour). The token is only ever sent to `https://api.github.com`.

The exit code is 0 when everything worked, 1 when an item failed (or `verify`
found a problem), and 2 for a bad manifest, an unreadable state file, or bad
arguments.

## Files on the drive

Everything the tool owns is in one hidden folder, so it fits whatever layout
the drive already has:

```
<root>/.toolkit-updater/
├── manifest.json   # what should be on the drive (you write this)
├── state.json      # what is installed: version, hash, file, manifest fingerprint (the tool writes this)
└── cache/          # partial downloads, emptied after each item
```

## Manifest

See [`examples/manifest.json`](examples/manifest.json). Each item has a
`name`, a `type`, and **one** of:

- `"path": "Programs/Rufus/rufus.exe"`: always saved under this exact name.
- `"dir": "Live_Operating_Systems"`: saved under its upstream file name
  (handy for Ventoy, whose menu shows file names).

When a new version is installed under a new name, the previous file is
deleted, but only if this tool installed it, it's in the same folder, its
contents are still exactly what was installed, and no other item claims it.
If you move an item to another folder, the old copy stays where it was.

An install overwrites any file already at the target path, unless that file
already is the verified upstream version (same SHA-256): then it is adopted
as installed without downloading (`check` still lists it as an update). Paths are
relative to `--root`, can't escape it, can't point into `.toolkit-updater/`,
and no part of them may end in a dot or space (Windows and exFAT drop those,
so two spellings would name one file). Letter case is ignored when comparing
paths, as on exFAT, and before writing or deleting, the tool also asks the
filesystem whether two names are really one file.

Each file has one owner: a `path` item owns its path, and every item owns the
file it last installed. An item that would write another item's file fails
with a message naming the owner, and nothing is overwritten. To move a file
from one item to another (for example swapping two paths), give the current
owner a new path and run `update` first. Renaming or removing an item
releases its file, which stays on the drive.

### `github_release`

| field | meaning |
|---|---|
| `repo` | `owner/name` |
| `asset` | glob (`*` any run of characters, `?` one character) that must match exactly one asset of the latest release; if it matches none or several, the item fails and says so |
| `checksum_asset` | optional glob for a `SHA256SUMS`-style asset, used when GitHub doesn't publish a digest for the asset |

The release tag is the version.

### `url`

| field | meaning |
|---|---|
| `url` | direct download link; must be `https://`, or `http://` with `sha256` set |
| `version` | the version you pinned; change it (and the URL) to upgrade. Leave it out for a link that always serves the latest file (e.g. Sysinternals): every `update` then downloads it and installs it when its bytes changed, and `check` reports "can't tell without downloading" |
| `checksum_url` | optional `https://` checksum file listing the download's file name |

### Common fields

| field | meaning |
|---|---|
| `sha256` | expected hash; when set, it overrides any upstream checksum. On a `github_release` item this pins one release: the next release will fail the check until you update or remove it |
| `check_every_hours` | skip the upstream check if the last one was this recent (0 = always, max 87600). Editing what the item downloads or where it goes makes the next run check it right away |
| `allow_unverified` | install even when no checksum is available (off by default) |
| `checksum_name` | the name to look up in the checksum file, when it differs from the download's name (e.g. `w64/putty.exe`) |
| `extract` | unpack a `.zip` download (needs `dir`): `"all"` unpacks everything into `dir`, or a file name pattern like `"*.iso"` takes just that one file out |

Checksum files may use the `sha256sum` layout (`HASH  name`), the BSD one
(`SHA256 (name) = HASH`) or OpenSSL's (`SHA256(name)= HASH`, or
`SHA2-256(name)= HASH` from OpenSSL 3). A name listed
under a folder (`w64/putty.exe`) is found by its file name when that's
unambiguous; otherwise set `checksum_name`.

Without a checksum from GitHub, a checksum file, or `sha256`, an item is
refused unless `allow_unverified` is `true`.

### Unpacking archives

The zip is verified first and unpacked into a staging folder. Unpacking runs
in a separate copy of the updater whose memory is capped (the archive's size
plus 4 GiB, which allows single files up to roughly 2 GB), so a damaged
archive or a zip bomb only fails its own item. Entries that would land outside
the folder are refused before anything is written, and an archive that
unpacks to more than 16 GiB in total is refused.

With `"extract": "all"`, if every file in the zip sits in one top-level
folder (`app-1.2/...`), that folder is dropped. The item owns its whole
`dir`: nothing else may install into it, the folder must be empty (or
already this item's) on the first install, and the tool refuses a `dir` that
is or goes through a symbolic link. To turn a plain download into an unpacked
folder, delete the old download first.

Upgrades update the folder in place, file by file, and never delete anything
of yours:

- Each file of the new version is moved into place. Only a file
  byte-identical to what this item last installed is ever replaced. Anything
  else in the way (a file you added or edited, one that got damaged, a folder
  of yours where the new version has a file, or the other way round) is
  renamed to `NAME.before-update` first (never to a name either version
  ships), and the update says so.
- A file only the previous version shipped is removed if it is unchanged;
  if you edited it, it stays.
- Everything else in the folder (settings the app saved, plugins, empty
  folders) is left alone.

Every path is checked (no symbolic links) before anything is moved. If a run
stops halfway, the folder holds a mix of both versions until the next run,
which finishes the job if it installs the same version (first installs
included). If a newer version is due by then, the update stops and tells you
how to clean up, rather than guess which files are whose. Paths recorded in
`state.json` are only trusted when they stay inside the root. `verify` checks every file the install
shipped and ignores files added later.

Changing an item's `extract` (or anything else about what it downloads)
reinstalls it on the next run, even without a new version.

## Not done yet

Adapters for distro ISO channels (for example "latest Ubuntu LTS") and Windows
ISOs, archive formats other than zip, parallel downloads, GPG signature
checks, and cleaning up files that are no longer in the manifest.

## License

Copyright (C) 2026 Hashim

This program is free software: you can redistribute it and/or modify it under
the terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version. See [LICENSE](LICENSE) for the full text.
