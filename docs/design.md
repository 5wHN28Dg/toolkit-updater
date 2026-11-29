# Design notes

Think of your USB toolkit like a **mini package repository + artifact cache**, not a folder full of random files.
Most people manage toolkit drives manually:
> “I downloaded Ventoy 8 months ago… maybe it’s outdated?”
That approach breaks at scale.
From first principles, the correct mental model is:
# The Problem Is Not “Updating Files”
The real problem is:
> **Maintaining trusted, versioned artifacts from multiple upstream sources**
Your USB contains different classes of things:
1.  **Applications**
	*   Rufus
	*   Ventoy
	*   MemTest86
	*   CPU-Z
	*   malware scanners
	*   recovery tools
1.  **Operating system images**
	*   Ubuntu ISO
	*   Windows ISO
	*   rescue Linux distros
	*   firmware recovery images
1.  **Portable utilities**
	*   NirSoft tools
	*   Sysinternals
	*   drivers
	*   scripts
1.  **Metadata**
	*   version numbers
	*   release dates
	*   checksums
	*   source URLs
---
# First-Principles Architecture
Your Nim app should not scan folders blindly.
Instead:
> The USB becomes a **stateful managed inventory system**
You need 4 layers:
---
# Layer 1 — Manifest Database (The Brain)
You need a single truth source.
Example:
```
{
  "items": [
    {
      "name": "Ventoy",
      "type": "github_release",
      "repo": "ventoy/Ventoy",
      "local_path": "/usb/tools/ventoy/",
      "version": "1.0.99"
    }
  ]
}
```
This is critical.
Without a manifest:
*   you cannot know what belongs there
*   you cannot automate updates
*   you cannot verify integrity
*   you cannot scale
---
# Layer 2 — Source Adapters
Each software source updates differently.
You need pluggable "updaters".
Think:
```
Updater Interface
    check_latest()
    compare_versions()
    download()
    verify()
```
Then implement adapters:
---
## GitHub Releases Adapter
For:
*   tools hosted on GitHub
Uses:
*   GitHub API
*   release tags
*   assets
---
## Direct Download Adapter
For:
*   random websites
*   ZIP links
Uses:
*   scrape version number
*   compare hashes
---
## Linux ISO Adapter
For:
*   Ubuntu
*   Fedora
*   Arch
*   rescue ISOs
Checks:
*   release metadata
*   checksum files
*   RSS feeds sometimes
---
## Windows ISO Adapter
Harder.
Windows ISOs are ugly because Microsoft hides distribution.
You may need:
*   official Media Creation Tool automation
*   UUP dump integration
*   generated ISO detection
---
# Layer 3 — State Tracking
You need to know:
```
what you HAVE
vs
what upstream HAS
```
Store local cache.
Example:
```
{
  "ventoy": {
    "installed_version": "1.0.98",
    "last_checked": "2026-05-02"
  }
}
```
---
# Layer 4 — Update Engine
Workflow:
```
Load manifest
→ iterate items
→ adapter checks upstream
→ compare version
→ download if newer
→ checksum verify
→ replace atomically
→ update metadata
```
---
# Correct Folder Structure
Do NOT make random folders.
Do this:
```
USB/
├── toolkit/
│   ├── apps/
│   ├── isos/
│   ├── scripts/
│   ├── drivers/
│   ├── metadata/
│   └── cache/
```
---
# Why Cache Matters
Never download directly into final destination.
Use:
```
cache/download.tmp
```
Then:
```
verify checksum
→ rename atomically
```
Otherwise:
*   interrupted download corrupts USB
*   partial ISO destroys bootability
---
# Nim Architecture (Ideal)
You want something like:
```
main.nim
manifest.nim
updater_engine.nim
adapters/
    github.nim
    iso.nim
    webpage.nim
storage.nim
checksum.nim
usb_sync.nim
```
---
# Nim Libraries You'll Likely Need
### HTTP
*   `httpclient`
### JSON
*   `json`
*   `jsonutils`
### Async
*   `asyncdispatch`
*   `asynchttpclient`
### Hashing
*   `checksums`
*   SHA256 libs
### HTML Parsing
*   `htmlparser`
*   `xmltree`
---
# Best Design Decision You Can Make
Do NOT tightly bind update logic to software.
Bad:
```
if app == "Ventoy"
```
Good:
```
adapter = github_release
```
Because:
> you are building a package manager, not a script.
---
# Ideal Manifest Example
```
{
  "name": "Ubuntu Desktop",
  "type": "iso",
  "source": "ubuntu",
  "channel": "lts",
  "architecture": "amd64",
  "path": "/isos/ubuntu.iso"
}
```
---
# What Makes This Feel "Official"
Your earlier concern about avoiding hacky feeling is correct.
The difference between a script and a system:
|Script|System|
|---|---|
|Imperative|Declarative|
|Hardcoded|Manifest-driven|
|Fragile|Adapter architecture|
|Manual paths|State registry|
|One-off|Extensible|
---
# Advanced Features Worth Building
---
## 1. Incremental Checking
Don't check everything every run.
Store:
```
last checked
```
Example:
*   ISOs → weekly
*   apps → daily
---
## 2. Parallel Downloads
Huge speed boost.
Nim async works well.
---
## 3. Hash Validation
Never trust downloads.
Validate:
*   SHA256
*   GPG signatures if possible
---
## 4. Deduplication
Store identical ISOs once.
Hardlink/symlink internally.
---
## 5. Smart Cleanup
Remove:
*   obsolete ISOs
*   old versions
*   abandoned tools
---
## 6. Portable Metadata
Store metadata ON USB.
Meaning:
> Plug USB into any machine → updater still understands state.
---
# The Deep First-Principles Insight
Your USB should not be treated as storage.
It should be treated as:
> a reproducible deployable environment
Meaning:
You could wipe the drive entirely and reconstruct it from manifest.
That is the ideal architecture.
---
# What You're Actually Building
This is not merely an updater.
You are building:
> a personal offline artifact/package distribution system
Very close conceptually to:
*   Nix
*   Homebrew
*   APT
*   Ventoy
But specialized for:
> portable IT recovery environments.
That is the clean architecture direction.
