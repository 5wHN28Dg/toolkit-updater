# Package

version       = "0.1.0"
author        = "Hashim"
description   = "Keeps the tools and ISOs on a USB toolkit drive up to date from a manifest"
license       = "GPL-3.0-or-later"
srcDir        = "src"
bin           = @["toolkit_updater"]
namedBin["toolkit_updater"] = "toolkit-updater"

# Dependencies

requires "nim >= 2.4.0"
requires "checksums >= 0.2.0"
requires "zippy >= 0.10.20"
