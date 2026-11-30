# SPDX-License-Identifier: GPL-3.0-or-later
import std/[unittest, strutils]
import toolkit_updater/util

suite "matchGlob":
  test "literal and wildcards":
    check matchGlob("ventoy-*-windows.zip", "ventoy-1.0.99-windows.zip")
    check not matchGlob("ventoy-*-windows.zip", "ventoy-1.0.99-linux.tar.gz")
    check matchGlob("rufus-?.??.exe", "rufus-4.11.exe")
    check not matchGlob("rufus-?.??.exe", "rufus-4.11p.exe")
    check matchGlob("*", "")
    check matchGlob("a*b*c", "aXXbYYc")
    check not matchGlob("a*b*c", "aXXbYY")

suite "sha256":
  test "known vectors":
    check sha256Of("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Of("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

suite "findInSums":
  const h1 = "a".repeat(64)
  const h2 = "B".repeat(64)
  test "GNU format, text and binary markers":
    let text = h1 & "  tool-1.0.iso\n" & h2 & " *tool-1.0.zip\n"
    check findInSums(text, "tool-1.0.iso") == h1
    check findInSums(text, "tool-1.0.zip") == "b".repeat(64)
    check findInSums(text, "missing.iso") == ""
  test "BSD format":
    check findInSums("SHA256 (x.iso) = " & h1 & "\n", "x.iso") == h1
  test "does not match a name that only contains the target":
    check findInSums(h1 & "  old-tool-1.0.iso\n", "tool-1.0.iso") == ""

suite "file names":
  test "from URL":
    check fileNameFromUrl("https://e.com/a/b/sys%20rescue.iso?x=1") == "sys rescue.iso"
  test "safety":
    check isSafeFileName("systemrescue-11.03-amd64.iso")
    check not isSafeFileName("../evil.iso")
    check not isSafeFileName("a:b.iso")
    check not isSafeFileName("")
    check not isSafeFileName("..")
