# toolkit-updater

A tool to auto update my USB toolkit.

You list what the drive should hold in a manifest that lives **on the drive**.
`toolkit-updater` asks each upstream source for its newest release, downloads
anything newer into a cache folder, checks its SHA-256, and only then moves it
into place. An interrupted download or a bad checksum never touches the file
that's already there.

## Build

Needs Nim 2.x and OpenSSL.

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
hour). The token is only ever sent to `api.github.com`.

The exit code is 0 when everything worked, 1 when an item failed, and 2 for a
bad manifest or bad arguments.

## Files on the drive

Everything the tool owns is in one hidden folder, so it fits whatever layout
the drive already has:

```
<root>/.toolkit-updater/
├── manifest.json   # what should be on the drive (you write this)
├── state.json      # what is installed: version, hash, file (the tool writes this)
└── cache/          # partial downloads, emptied after each item
```

## Manifest

See [`examples/manifest.json`](examples/manifest.json). Each item has a
`name`, a `type`, and **one** of:

- `"path": "Programs/Rufus/rufus.exe"`: always saved under this exact name.
- `"dir": "Live_Operating_Systems"`: saved under its upstream file name
  (handy for Ventoy, whose menu shows file names). When a new version arrives
  under a new name, the previous file is deleted, but only if this tool
  installed it.

Paths are relative to `--root` and can't escape it.

### `github_release`

| field | meaning |
|---|---|
| `repo` | `owner/name` |
| `asset` | glob (`*`, `?`) that must match exactly one asset of the latest release |
| `checksum_asset` | optional glob for a `SHA256SUMS`-style asset, used when GitHub doesn't publish a digest for the asset |

The release tag is the version.

### `url`

| field | meaning |
|---|---|
| `url` | direct download link |
| `version` | the version you pinned; change it (and the URL) to upgrade |
| `checksum_url` | optional checksum file listing the download's file name |

### Common fields

| field | meaning |
|---|---|
| `sha256` | expected hash; when set, it overrides any upstream checksum |
| `check_every_hours` | skip the upstream check if the last one was this recent (0 = always) |
| `allow_unverified` | install even when no checksum is available (off by default) |

Without a checksum from GitHub, a checksum file, or `sha256`, an item is
refused unless `allow_unverified` is `true`.

## Not done yet

Adapters for distro ISO channels (for example "latest Ubuntu LTS") and Windows
ISOs, unpacking archives, parallel downloads, GPG signature checks, and
cleaning up files that are no longer in the manifest.
