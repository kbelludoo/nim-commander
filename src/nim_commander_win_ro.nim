## Windows read-only stdio backend. Local operator selects workspace.
import std/[json, os, strutils, sequtils]
from std/unicode import validateUtf8
when not defined(windows): {.error: "Windows only".}
const
  Version = "0.2.1-win-ro"
  Protocol = "2025-11-25"
  MaxFrame = 2 * 1024 * 1024
  MaxFile = 256 * 1024
  MaxVisited = 200
  MaxSearchBytes = 4 * 1024 * 1024
  AttrDirectory = 0x10'u32
  AttrReparse = 0x400'u32
  ShareRead = 1'u32
  OpenExisting = 3'u32
  ReadAttributes = 0x80'u32
  GenericRead = 0x80000000'u32
  OpenReparse = 0x00200000'u32
  BackupSemantics = 0x02000000'u32
  DiskType = 1'u32

type
  Config = object
    root: string
  ToolError = object of CatchableError
  FileTime {.bycopy.} = object
    low, high: uint32
  HandleInfo {.bycopy.} = object
    attrs: uint32
    created, accessed, modified: FileTime
    volume, sizeHigh, sizeLow, links, indexHigh, indexLow: uint32
  Handle = pointer
  Guard = object
    handles: seq[Handle]
    path: string
    info: HandleInfo

proc createFileW(p: WideCString, access, share: uint32, sec: pointer,
                 disposition, flags: uint32, templateFile: Handle): Handle
    {.stdcall, importc: "CreateFileW", dynlib: "kernel32".}
proc closeHandle(h: Handle): int32 {.stdcall, importc: "CloseHandle", dynlib: "kernel32".}
proc fileInfo(h: Handle, info: ptr HandleInfo): int32 {.stdcall, importc: "GetFileInformationByHandle", dynlib: "kernel32".}
proc fileType(h: Handle): uint32 {.stdcall, importc: "GetFileType", dynlib: "kernel32".}
proc readBytes(h: Handle, data: pointer, size: uint32, count: ptr uint32, overlap: pointer): int32
    {.stdcall, importc: "ReadFile", dynlib: "kernel32".}
proc driveType(p: WideCString): uint32 {.stdcall, importc: "GetDriveTypeW", dynlib: "kernel32".}
proc uptime(): uint64 {.stdcall, importc: "GetTickCount64", dynlib: "kernel32".}
proc fail(s: string) {.noreturn.} = raise newException(ToolError, s)
proc close(g: var Guard) =
  for i in countdown(g.handles.high, 0):
    discard closeHandle(g.handles[i])
  g.handles.setLen(0)

proc validPart(s: string; relative: bool): bool =
  if s.len == 0 or s in [".",".."] or s[^1] in {'.',' '}: return false
  let stem = s.split('.')[0].toLowerAscii.strip
  if stem in ["con","prn","aux","nul","credentials","secrets","passwords"] or
     stem.startsWith("com") and stem.len == 4 and stem[^1] in Digits or
     stem.startsWith("lpt") and stem.len == 4 and stem[^1] in Digits: return false
  if s.anyIt(it in {'\0','/', '\\', ':', '*', '?', '"', '<', '>', '|','~'} or ord(it) < 32): return false
  if relative and (s[0] == '.' or s.anyIt(it notin Letters + Digits + {'_', '-', '.', ' '})): return false
  true
proc relativeParts(path: string): seq[string] =
  if path in [".",""]: return
  if path.len > 1024: fail("Invalid path")
  for s in path.replace('\\','/').split('/'):
    if not validPart(s, true): fail("Invalid path")
    result.add s

proc acquire(g: var Guard, path: string, wantDirectory: bool) =
  let h = createFileW(newWideCString(path), if wantDirectory: ReadAttributes else: GenericRead,
                      ShareRead, nil, OpenExisting, OpenReparse or BackupSemantics, nil)
  if h == cast[Handle](-1) or h == nil: fail("Missing, busy or inaccessible")
  g.handles.add h
  var info: HandleInfo
  if fileInfo(h, addr info) == 0 or fileType(h) != DiskType or
     (info.attrs and AttrReparse) != 0 or ((info.attrs and AttrDirectory) != 0) != wantDirectory:
    fail("Invalid node or reparse point")
  if not wantDirectory and info.links != 1: fail("Hardlinks are not supported")
  g.path = path
  g.info = info

proc guarded(c: Config, path: string, wantDirectory: bool): Guard =
  let root = c.root.replace('/','\\')
  if root.len < 4 or root[0] notin Letters or root[1] != ':' or root[2] != '\\' or root[^1] == '\\':
    fail("Expected a dedicated local drive directory")
  let drive = root[0..2]
  if driveType(newWideCString(drive)) != 3'u32: fail("Expected fixed local drive")
  let rootParts = root[3..^1].split('\\')
  var full = drive
  try:
    result.acquire(full,true)
    for s in rootParts:
      if not validPart(s,false): fail("Invalid workspace component")
      full = full / s
      result.acquire(full,true)
    let parts = relativeParts(path)
    if parts.len == 0 and not wantDirectory: fail("Expected file")
    for i,s in parts:
      full = full / s
      result.acquire(full, i < parts.high or wantDirectory)
  except CatchableError:
    result.close()
    raise

proc readSafe(c: Config, path: string): string =
  if path.splitFile.ext.toLowerAscii notin [".nim",".md",".txt",".csv",".json",".log"]:
    fail("Unsupported extension")
  var g = guarded(c,path,false)
  defer: g.close()
  let infoSize = (uint64(g.info.sizeHigh) shl 32) or uint64(g.info.sizeLow)
  if infoSize > uint64(MaxFile): fail("File too large")
  result = newString(MaxFile+1)
  var n: uint32
  var total = 0
  while total <= MaxFile:
    if readBytes(g.handles[^1], addr result[total], uint32(MaxFile+1-total), addr n, nil) == 0:
      fail("Read failed")
    if n == 0: break
    total += int(n)
  if total > MaxFile: fail("File too large")
  result.setLen(total)
  if '\0' in result or validateUtf8(result) != -1: fail("Expected bounded UTF-8")

proc stringArg(args: JsonNode, key: string): string =
  if args.kind != JObject or not args.hasKey(key) or args[key].kind != JString:
    fail("Expected string: " & key)
  args[key].getStr

proc schema(properties: JsonNode; required: seq[string]): JsonNode =
  %*{"type": "object", "properties": properties, "required": required,
     "additionalProperties": false}

proc tool(name, description: string, inputs: JsonNode, readOnly: bool): JsonNode =
  %*{"name": name, "description": description, "inputSchema": inputs,
     "annotations": {"readOnlyHint": readOnly, "destructiveHint": not readOnly,
                     "openWorldHint": false}}

proc toolsList(cfg: Config): JsonNode =
  let path = %*{"path":{"type":"string"}}
  %*{"tools": [
    tool("host_stats","Read uptime, PID and version",schema(%*{},@[]),true),
    tool("list_directory","List a bounded set of names inside workspace",schema(path,@["path"]),true),
    tool("read_file","Read bounded UTF-8 file inside workspace",schema(path,@["path"]),true),
    tool("search","Find files containing literal text in one directory",schema(%*{"path":{"type":"string"},"query":{"type":"string"}},@["path","query"]),true),
    tool("list_tasks","List available tasks (none in read-only build)",schema(%*{},@[]),true)
  ]}
proc validateArgs(args: JsonNode, keys: seq[string]) =
  if args.kind != JObject: fail("arguments must be an object")
  for key, _ in args:
    if key notin keys: fail("Unexpected argument")
  for key in keys: discard args.stringArg(key)

proc execute(cfg:Config,name:string,args:JsonNode):JsonNode =
  case name
  of "host_stats":
    validateArgs(args,@[])
    return %*{"pid":getCurrentProcessId(),"uptimeMs":uptime(),"version":Version}
  of "list_directory","search":
    if name=="search":
      validateArgs(args,@["path","query"])
      if args["query"].getStr.len notin 1..4096: fail("Invalid query")
    else: validateArgs(args,@["path"])
    let path = args["path"].getStr
    var base = guarded(cfg,path,true)
    defer: base.close()
    var entries = newJArray()
    var visited = 0
    var budget = MaxSearchBytes
    var truncated = false
    for kind,p in walkDir(base.path):
      if visited >= MaxVisited or (name=="search" and budget < MaxFile):
        truncated = true
        break
      inc visited
      let leaf = p.extractFilename
      if not validPart(leaf,true) or kind notin {pcFile,pcDir}: continue
      let rel = if path in [".",""]: leaf else: path / leaf
      try:
        if name=="search":
          if kind != pcFile: continue
          budget -= MaxFile
          let content = readSafe(cfg,rel)
          if args["query"].getStr notin content: continue
        else:
          var item = guarded(cfg,rel,kind == pcDir)
          item.close()
        entries.add %leaf
      except CatchableError: continue
    return %*{"entries": entries,"visited":visited,"truncated":truncated}
  of "read_file":
    validateArgs(args,@["path"])
    return %readSafe(cfg,args["path"].getStr)
  of "list_tasks":
    validateArgs(args,@[])
    return newJArray()
  of "create_file","replace_file","run_task","stop_task","task_status":
    fail("Read-only build; writes and task execution disabled")
  else: fail("Unknown tool")

proc callTool(cfg:Config,name:string,args:JsonNode):JsonNode =
  execute(cfg,name,args)

proc mainConfig():Config =
  if paramCount() != 0: fail("Read-only build accepts no arguments")
  let local = getEnv("LOCALAPPDATA")
  if local.len == 0: fail("LOCALAPPDATA required")
  result.root = local / "NimCommander" / "workspace"
  var g = guarded(result,".",true)
  g.close()

proc rpcError(id: JsonNode, code: int, msg: string): JsonNode =
  %*{"jsonrpc":"2.0", "id":id, "error":{"code":code,"message":msg}}
proc rpcResult(id, data: JsonNode): JsonNode =
  %*{"jsonrpc":"2.0", "id":id, "result":data}

proc dispatch(cfg: Config, request: JsonNode, initialized: var bool): JsonNode =
  if request.kind != JObject or request{"jsonrpc"}.getStr != "2.0" or
      request{"method"}.isNil or request["method"].kind != JString:
    return rpcError(newJNull(), -32600, "Invalid request")
  let id = request{"id"}
  if id.isNil: return nil # JSON-RPC notifications never receive a response
  if id.kind notin {JInt, JString}: return rpcError(newJNull(), -32600, "Invalid id")
  let rpcMethod = request["method"].getStr
  let params = if request.hasKey("params"): request["params"] else: newJObject()
  case rpcMethod
  of "initialize":
    if params.kind != JObject: return rpcError(id, -32602, "Invalid params")
    initialized = true
    let version = params{"protocolVersion"}.getStr
    let selected = if version in ["2024-11-05","2025-03-26","2025-06-18",Protocol]: version else: Protocol
    rpcResult(id, %*{"protocolVersion": selected, "capabilities":{"tools":{}},
                     "serverInfo":{"name":"nim-commander","version":Version}})
  of "ping": rpcResult(id, newJObject())
  of "tools/list":
    if not initialized: return rpcError(id, -32002, "Initialize first")
    rpcResult(id, toolsList(cfg))
  of "tools/call":
    if not initialized: return rpcError(id, -32002, "Initialize first")
    if params.kind != JObject or params{"name"}.isNil or params["name"].kind != JString:
      return rpcError(id, -32602, "Invalid params")
    try:
      let args = if params.hasKey("arguments"): params["arguments"] else: newJObject()
      let data = callTool(cfg, params["name"].getStr, args)
      rpcResult(id, %*{"content":[{"type":"text","text": $data}], "isError":false})
    except ToolError as e:
      rpcResult(id, %*{"content":[{"type":"text","text":e.msg}], "isError":true})
    except CatchableError:
      rpcResult(id, %*{"content":[{"type":"text","text":"Operation failed"}], "isError":true})
  else: rpcError(id, -32601, "Method not found")

proc readFrame(): tuple[available: bool, oversized: bool, data: string] =
  # Bounded line reader, even for a malicious oversized frame.
  while true:
    let c = stdin.readChar()
    if c == '\n':
      result.available = true
      return
    if result.data.len >= MaxFrame:
      result.oversized = true
    elif not result.oversized:
      result.data.add c

proc main() =
  let cfg=mainConfig()
  var initialized = false
  while not stdin.endOfFile:
    var response: JsonNode
    try:
      let frame = readFrame()
      if not frame.available: break
      if frame.oversized: response = rpcError(newJNull(), -32600, "Frame too large")
      else:
        try: response = dispatch(cfg, parseJson(frame.data), initialized)
        except JsonParsingError: response = rpcError(newJNull(), -32700, "Parse error")
    except EOFError: break
    except CatchableError: response = rpcError(newJNull(), -32603, "Internal error")
    if response != nil:
      stdout.writeLine($response)
      stdout.flushFile()

when isMainModule: main()
