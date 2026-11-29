## Small pure helpers: glob matching, hashing, checksum-file parsing.

import std/[os, sequtils, strutils, uri]
import checksums/sha2
when defined(posix): import std/posix

proc syncFile*(path: string) =
  ## Force a file's data onto the drive, so a later rename can't land first.
  ## Raises if the drive reports a write error.
  when defined(posix):
    let fd = posix.open(path.cstring, O_RDONLY)
    if fd < 0: raiseOSError(osLastError(), path)
    let rc = fsync(fd)
    let err = osLastError()
    discard posix.close(fd)
    if rc != 0: raiseOSError(err, path)

proc syncDir*(path: string) =
  ## Force a folder's entries (renames, new files) onto the drive. Best
  ## effort: some filesystems don't support syncing folders.
  when defined(posix):
    let fd = posix.open(path.cstring, O_RDONLY)
    if fd >= 0:
      discard fsync(fd)
      discard posix.close(fd)

proc matchGlob*(pattern, s: string): bool =
  ## `*` matches any run of characters, `?` matches one character.
  var p, i = 0
  var starP = -1
  var starI = 0
  while i < s.len:
    if p < pattern.len and (pattern[p] == '?' or pattern[p] == s[i]):
      inc p; inc i
    elif p < pattern.len and pattern[p] == '*':
      starP = p; starI = i; inc p
    elif starP >= 0:
      p = starP + 1; inc starI; i = starI
    else:
      return false
  while p < pattern.len and pattern[p] == '*': inc p
  p == pattern.len

proc toHex(d: openArray[char]): string =
  const digits = "0123456789abcdef"
  for c in d:
    result.add digits[ord(c) shr 4]
    result.add digits[ord(c) and 0xF]

proc sha256File*(path: string): string =
  var ctx = initSha_256()
  var f = open(path, fmRead)
  defer: f.close()
  var buf = newString(1 shl 20)
  while true:
    let n = f.readBuffer(buf[0].addr, buf.len)
    if n <= 0: break
    ctx.update(buf.toOpenArray(0, n - 1))
  toHex(ctx.digest)

proc sha256Of*(data: string): string =
  var ctx = initSha_256()
  ctx.update(data)
  toHex(ctx.digest)

proc isSha256Hex(h: string): bool = h.len == 64 and h.allCharsInSet(HexDigits)

proc parseSumsLine(line: string): (string, string) =
  ## (name, hash) from one checksum-file line, or ("", "").
  ## Formats: "HASH  name", "HASH *name", "SHA256 (name) = HASH",
  ## "SHA256(name)= HASH" and "SHA2-256(name)= HASH" (OpenSSL 1 and 3).
  for prefix in ["SHA256 (", "SHA256(", "SHA2-256 (", "SHA2-256("]:
    if line.startsWith(prefix):
      let close = line.rfind(')')
      let eq = line.find('=', max(close, 0))
      if close > prefix.len and eq > close:
        let h = line[eq + 1 .. ^1].strip
        if isSha256Hex(h): return (line[prefix.len ..< close], h.toLowerAscii)
      return ("", "")
  let parts = line.splitWhitespace(maxsplit = 1)
  if parts.len != 2 or not isSha256Hex(parts[0]): return ("", "")
  var name = parts[1].strip
  if name.startsWith('*'): name = name[1 .. ^1]
  if name.startsWith("./"): name = name[2 .. ^1]
  (name, parts[0].toLowerAscii)

proc headingAlgorithm(line: string): string =
  ## For a section heading in a multi-algorithm checksum file ("### B3SUMS:",
  ## "# SHA-256 checksums", "SHA256SUMS:"), the algorithm it names, such as
  ## "SHA256" or "B3"; "" for any other line. The whole line must be just an
  ## algorithm name and an optional word like SUMS, so a comment that merely
  ## mentions an algorithm ("# MD5 is deprecated") is not a heading.
  var norm = ""
  for c in line.toUpperAscii:
    if c in {'A'..'Z', '0'..'9'}: norm.add c
  if norm.endsWith("TXT"): norm.setLen(norm.len - 3)
  const names = ["SHA3512", "SHA3384", "SHA3256", "SHA3224", "SHA2512", "SHA2384",
                 "SHA2256", "SHA2224", "SHA512", "SHA384", "SHA256", "SHA224", "SHA1",
                 "BLAKE2B", "BLAKE2S", "BLAKE3", "BLAKE2", "CRC32", "XXH64", "XXH3",
                 "MD5", "B2", "B3"]
  const words = ["", "SUM", "SUMS", "CHECKSUM", "CHECKSUMS", "HASH", "HASHES"]
  for n in names:
    for w in words:
      if norm == n & w:
        return if n == "SHA2256": "SHA256" else: n
  ""

proc findInSums*(text, fileName: string): string =
  ## Finds the SHA-256 for `fileName` in a checksum file. An exact name match
  ## wins; otherwise a name under a folder ("w64/putty.exe") counts when every
  ## such entry agrees on the hash. Returns "" when not listed or ambiguous.
  var underFolder: seq[string]
  # Files like Clonezilla's CHECKSUMS.TXT list several algorithms under
  # headings ("### SHA256SUMS:", "### B3SUMS:"), and BLAKE3 hashes look just
  # like SHA-256 ones. After a heading, only a SHA-256 section counts.
  var section = ""
  for raw in text.splitLines:
    let line = raw.strip
    if line.len == 0: continue
    let (name, hash) = parseSumsLine(line)
    if name.len == 0:
      if line.startsWith('#') or line.endsWith(':'):
        let algo = headingAlgorithm(line)
        if algo.len > 0: section = algo
      continue
    if section.len > 0 and section != "SHA256": continue
    if name == fileName: return hash
    if name.endsWith("/" & fileName): underFolder.add hash
  if underFolder.len > 0 and underFolder.allIt(it == underFolder[0]):
    return underFolder[0]
  ""

proc fileNameFromUrl*(url: string): string =
  let path = parseUri(url).path
  result = decodeUrl(path[path.rfind('/') + 1 .. ^1], decodePlus = false)

proc isSafeFileName*(name: string): bool =
  ## A plain file name we are willing to create: no folders, no names that
  ## exFAT/FAT (which most USB drives use) would reject.
  name.len > 0 and name.len <= 255 and name notin [".", ".."] and
    name[^1] notin {'.', ' '} and
    not name.anyIt(it in {'/', '\\', ':', '*', '?', '"', '<', '>', '|'} or ord(it) < 32)
