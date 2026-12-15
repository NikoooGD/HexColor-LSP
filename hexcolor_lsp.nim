
# hexcolor_lsp - generic documentColor server for ANY filetype
# Build: nim c -d:release -o:hexcolor_lsp hexcolor_lsp.nim
# Protocol: JSON-RPC over stdio, only implements:
#   initialize, initialized, textDocument/didOpen, didChange, documentColor
# Fixes:
#   - `method` -> `rpcMethod` (method is a Nim keyword)
#   - parseHexInt(...).float / 255.0 (int / float type mismatch)
#   - FileStream for stdio (File.read / readStr / readBuffer are Stream-only / flaky)
#   - `out` -> `colors` (out shadows system.out)
#   - Single while findBounds loop (was findAll + inner while = 3x-Nx duplicates)
#   - textDocumentSync: 1 advertised (didChange expects full text)
#   - try/except around loop (one bad message no longer kills server -> StreamClosed)

import json, strutils, re, tables, streams, os

var docs = initTable[string, string]()

# Use FileStream for stdio - File.readLine / readBuffer is flaky for LSP
let input = newFileStream(stdin)
let output = newFileStream(stdout)

proc logDebug(s: string) =
  try:
    let f = open("/tmp/hexcolor.log", fmAppend)
    f.writeLine(s)
    f.close()
  except: discard

proc send(id: JsonNode, result: JsonNode) =
  try:
    let payload = $(%*{"jsonrpc": "2.0", "id": id, "result": result})
    logDebug("sending: " & payload)
    output.write("Content-Length: " & $payload.len & "\r\n\r\n" & payload)
    output.flush()
  except Exception as e:
    logDebug("send failed: " & e.msg)

proc hexToColor(hex: string): JsonNode =
  # "#ff8800" -> {red: 1.0, green: 0.53, blue: 0.0, alpha: 1.0}
  var h = hex[1..^1]
  if h.len == 3:
    h = $h[0] & $h[0] & $h[1] & $h[1] & $h[2] & $h[2]
  if h.len == 8: h = h[0..5] # strip alpha #RRGGBBAA -> #RRGGBB
  if h.len != 6: return nil
  let r = parseHexInt(h[0..1]).float / 255.0
  let g = parseHexInt(h[2..3]).float / 255.0
  let b = parseHexInt(h[4..5]).float / 255.0
  return %*{"red": r, "green": g, "blue": b, "alpha": 1.0}

proc findColors(uri: string): JsonNode =
  var colors = newJArray()
  let text = docs.getOrDefault(uri, "")
  let lines = text.splitLines()
  # matches #RGB, #RRGGBB, #RRGGBBAA, 0xRRGGBB
  let pattern = re(r"#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})\b|0x([0-9a-fA-F]{6})\b")
  for lineNo, line in lines:
    # Single while loop, start advances, one pass per line
    var start = 0
    while true:
      let bounds = line.findBounds(pattern, start)
      if bounds.first < 0: break
      let hexStr = line[bounds.first..bounds.last]
      let cleanHex = if hexStr.startsWith("0x"): "#" & hexStr[2..^1] else: hexStr
      let color = hexToColor(cleanHex)
      if color != nil:
        colors.add(%*{
          "range": {
            "start": {"line": lineNo, "character": bounds.first},
            "end": {"line": lineNo, "character": bounds.last + 1}
          },
          "color": color
        })
      start = bounds.last + 1
  return colors

# --- main JSON-RPC loop ---
while true:
  try:
    var contentLen = 0
    # Read headers until blank line
    while true:
      let line = input.readLine()
      if line == "":
        break
      let clean = line.strip()
      if clean == "":
        break
      if clean.toLowerAscii().startsWith("content-length:"):
        contentLen = parseInt(clean.split(":")[1].strip())
      # ignore Content-Type, etc.

    if contentLen == 0:
      if input.atEnd():
        logDebug("input atEnd, exiting")
        break
      continue

    let body = input.readStr(contentLen)
    logDebug("got body: " & body)
    let msg = parseJson(body)
    let rpcMethod = msg{"method"}.getStr("")
    let id = msg{"id"}
    logDebug("method=" & rpcMethod)

    case rpcMethod
    of "initialize":
      send(id, %*{
        "capabilities": {
          "textDocumentSync": 1,
          "colorProvider": true
        },
        "serverInfo": {"name": "hexcolor-lsp", "version": "0.1.0"}
      })
    of "initialized":
      discard
    of "textDocument/didOpen":
      let uri = msg["params"]["textDocument"]["uri"].getStr("")
      docs[uri] = msg["params"]["textDocument"]["text"].getStr("")
    of "textDocument/didChange":
      let uri = msg["params"]["textDocument"]["uri"].getStr("")
      # Full sync only - safe because we advertised textDocumentSync: 1
      for change in msg["params"]["contentChanges"]:
        docs[uri] = change{"text"}.getStr("")
    of "textDocument/documentColor":
      let uri = msg["params"]["textDocument"]["uri"].getStr("")
      send(id, findColors(uri))
    of "shutdown":
      send(id, newJNull())
    of "exit":
      logDebug("exit notification, quitting")
      break
    else:
      # Unknown method - don't crash, don't reply if it's a notification (id == null)
      if id.kind != JNull:
        send(id, newJNull())
  except EOFError:
    logDebug("EOFError, exiting")
    break
  except Exception as e:
    # NEVER exit on a bad message - log it and keep going
    # This was the StreamClosed cause: one bad parse killed the server
    logDebug("loop error: " & e.msg & " - continuing")
    continue
