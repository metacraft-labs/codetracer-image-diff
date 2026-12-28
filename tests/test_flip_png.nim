## tests/test_flip_png.nim
##
## End-to-end check on `renderFlipPng`: take a non-trivial FLIP result
## (the subpixel-shift fixture from test_flip_subpixel.nim — which has
## visible error along the edge), render to PNG, then verify:
##
##   1. The output file exists.
##   2. It has more than 500 bytes (a degenerate PNG is ~67 bytes;
##      our magma-mapped 256x256 image should be in the kilobytes
##      range).
##   3. The first 8 bytes are the PNG magic signature
##      (89 50 4E 47 0D 0A 1A 0A).
##   4. The file on disk equals the PNG encoder's output bytes.
##   5. A missing parent directory still raises, with the path in the
##      message.
##   6. A destination that opens but cannot take the bytes (Linux
##      `/dev/full`; a POSIX file-size limit on Linux and macOS) raises
##      instead of reporting success.

import std/[os, strformat, strutils, tempfiles]
import ../src/image_diff
when defined(posix):
  import std/posix
  var rlimitFsize {.importc: "RLIMIT_FSIZE", header: "<sys/resource.h>".}: cint

const
  W = 256
  H = 256
  C = 4

proc makeSplitImage(shift: int): seq[byte] =
  result = newSeq[byte](W * H * C)
  let blackLeft = (W - 64) div 2 + shift
  let blackRight = blackLeft + 64
  let blackTop = (H - 128) div 2
  let blackBottom = blackTop + 128
  for y in 0 ..< H:
    for x in 0 ..< W:
      let i = (y * W + x) * C
      let inBlack = (x >= blackLeft and x < blackRight and
                     y >= blackTop and y < blackBottom)
      let v = if inBlack: byte(0) else: byte(192)
      result[i + 0] = v
      result[i + 1] = v
      result[i + 2] = v
      result[i + 3] = 255

# Same 9-stop magma ramp as `png_writer.nim`, so this test can rebuild
# the encoder input and compare the file with `stbi_write_png_to_mem`.
const magmaStops: array[9, array[3, float32]] = [
  [0.0010f, 0.0004f, 0.0139f],
  [0.0900f, 0.0454f, 0.2415f],
  [0.2541f, 0.0606f, 0.4260f],
  [0.4222f, 0.1187f, 0.4961f],
  [0.5805f, 0.1772f, 0.5046f],
  [0.7332f, 0.2350f, 0.4759f],
  [0.8782f, 0.3402f, 0.3725f],
  [0.9755f, 0.5470f, 0.3027f],
  [0.9871f, 0.9914f, 0.7491f],
]

proc magmaSample(t: float32): array[3, byte] =
  var u = t
  if u < 0.0f: u = 0.0f
  elif u > 1.0f: u = 1.0f
  let f = u * float32(magmaStops.high)
  let i = int(f)
  let frac = f - float32(i)
  let i2 = if i >= magmaStops.high: magmaStops.high else: i + 1
  let a = magmaStops[i]
  let b = magmaStops[i2]
  let r = a[0] + frac * (b[0] - a[0])
  let g = a[1] + frac * (b[1] - a[1])
  let bl = a[2] + frac * (b[2] - a[2])
  result[0] = byte(min(255, max(0, int(r * 255.0f + 0.5f))))
  result[1] = byte(min(255, max(0, int(g * 255.0f + 0.5f))))
  result[2] = byte(min(255, max(0, int(bl * 255.0f + 0.5f))))

proc stbi_write_png_to_mem(pixels: pointer; strideBytes, x, y, n: cint;
                           outLen: ptr cint): pointer {.importc, cdecl.}

proc c_free(p: pointer) {.importc: "free", header: "<stdlib.h>".}

proc encodeErrorMapPng(errorMap: openArray[float32]; width, height: int): string =
  var rgb = newSeq[byte](width * height * 3)
  for i in 0 ..< errorMap.len:
    let c = magmaSample(errorMap[i])
    rgb[i * 3 + 0] = c[0]
    rgb[i * 3 + 1] = c[1]
    rgb[i * 3 + 2] = c[2]
  var outLen: cint = 0
  let png = stbi_write_png_to_mem(addr rgb[0], cint(width * 3),
                                  cint(width), cint(height), cint(3),
                                  addr outLen)
  doAssert png != nil, "stbi_write_png_to_mem returned nil"
  doAssert outLen > 0, "stbi_write_png_to_mem returned an empty PNG"
  result = newString(outLen)
  copyMem(addr result[0], png, outLen)
  c_free(png)

proc readAllBytes(path: string): string =
  readFile(path)

proc expectRenderRaises(res: FlipResult; dst, label: string) =
  var raised = false
  var msg = ""
  try:
    renderFlipPng(res, dst)
  except FlipError as e:
    raised = true
    msg = e.msg
  doAssert raised, label & ": renderFlipPng reported success for " & dst
  doAssert dst in msg, label & ": error message missing path " & dst &
    "; got: " & msg

let reference = makeSplitImage(0)
let candidate = makeSplitImage(1)
let res = flip(reference, candidate, W, H, C)

let outDir = currentSourcePath().parentDir() / "output"
createDir(outDir)
let outPath = outDir / "flip_subpixel_error.png"

if fileExists(outPath):
  removeFile(outPath)

renderFlipPng(res, outPath)

doAssert fileExists(outPath), "PNG was not written: " & outPath

let info = getFileInfo(outPath)
echo &"png: {outPath} ({info.size} bytes)"

doAssert info.size > 500,
  &"PNG should be > 500 bytes, got {info.size} bytes"

# Check the PNG magic signature: 89 50 4E 47 0D 0A 1A 0A
const pngMagic = [
  byte(0x89), byte(0x50), byte(0x4e), byte(0x47),
  byte(0x0d), byte(0x0a), byte(0x1a), byte(0x0a),
]

block:
  let f = open(outPath, fmRead)
  defer: f.close()
  var buf: array[8, byte]
  let nRead = f.readBytes(buf, 0, 8)
  doAssert nRead == 8, &"could not read 8 bytes from {outPath}, got {nRead}"
  for i in 0 ..< 8:
    doAssert buf[i] == pngMagic[i],
      &"PNG magic mismatch at byte {i}: got 0x{buf[i].int.toHex(2)}, " &
      &"expected 0x{pngMagic[i].int.toHex(2)}"

let encoded = encodeErrorMapPng(res.errorMap, res.width, res.height)
let onDisk = readAllBytes(outPath)
doAssert onDisk.len == encoded.len,
  &"PNG on disk is {onDisk.len} bytes, encoder produced {encoded.len}"
doAssert onDisk == encoded,
  "PNG on disk differs from the encoder output"

let workDir = createTempDir("flip-png-", "")
try:
  let nestedPath = workDir / "nested.png"
  renderFlipPng(res, nestedPath)
  doAssert fileExists(nestedPath), "PNG was not written: " & nestedPath
  doAssert readAllBytes(nestedPath) == encoded,
    "nested PNG differs from the encoder output"

  let unicodePath = workDir / "ошибка-テスト.png"
  renderFlipPng(res, unicodePath)
  doAssert fileExists(unicodePath), "PNG was not written: " & unicodePath
  doAssert readAllBytes(unicodePath) == encoded,
    "non-ASCII PNG differs from the encoder output"

  let missingDirPath = workDir / "no-such-dir" / "out.png"
  expectRenderRaises(res, missingDirPath, "missing directory")

  when defined(linux):
    # `fileExists` is false for character devices, so probe by opening.
    var fullDev: File
    if open(fullDev, "/dev/full", fmWrite):
      fullDev.close()
      expectRenderRaises(res, "/dev/full", "linux /dev/full")
    else:
      echo "skip linux /dev/full: /dev/full could not be opened"
  else:
    echo "skip linux /dev/full: /dev/full is a Linux device"

  when defined(posix):
    # A per-process file-size limit makes a write fail after open without
    # filling a disk or needing extra rights. Linux and macOS both have it;
    # Windows does not. SIGXFSZ must be ignored or the process dies on the
    # failed write. Nim's posix module exports getrlimit/setrlimit but not
    # RLIMIT_FSIZE, so the constant comes from the C header.
    block:
      var oldLim: RLimit
      if getrlimit(rlimitFsize, oldLim) != 0:
        echo "skip posix file-size limit: getrlimit failed"
      else:
        var lim = oldLim
        # The magma PNG for this fixture is a few kilobytes; 64 bytes is
        # below any complete encoding and above an empty write.
        lim.rlim_cur = 64
        # `sigaction` and not `signal`, which returns nothing in Nim 2.2.4.
        var ignoring, previous: Sigaction
        ignoring.sa_handler = SIG_IGN
        discard sigemptyset(ignoring.sa_mask)
        doAssert sigaction(SIGXFSZ, ignoring, previous) == 0
        if setrlimit(rlimitFsize, lim) != 0:
          discard sigaction(SIGXFSZ, previous)
          echo "skip posix file-size limit: setrlimit failed"
        else:
          let limitedPath = workDir / "size-limit.png"
          try:
            expectRenderRaises(res, limitedPath, "posix file-size limit")
          finally:
            discard setrlimit(rlimitFsize, oldLim)
            discard sigaction(SIGXFSZ, previous)
  else:
    echo "skip posix file-size limit: RLIMIT_FSIZE is POSIX-only; " &
      "Windows has no unprivileged device that opens and then fails writes"
finally:
  try: removeDir(workDir)
  except CatchableError: discard

echo "test_flip_png: PASSED"
