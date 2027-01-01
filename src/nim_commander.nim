## Nim Commander 0.1 — local MCP stdio, Linux only.
## There is deliberately no network listener, remote shell or root elevation.
when not defined(linux):
  {.error: "v0.1 uses Linux descriptor-relative file access; Windows backend is not implemented".}

import std/[json, os, osproc, strutils, strtabs, posix, monotimes, times, algorithm, sysrand]
from std/unicode import validateUtf8

const
  Version = "0.1.0"
  Protocol = "2025-11-25"
  MaxFrame = 2 * 1024 * 1024
  MaxFile = 256 * 1024
  MaxOutput = 64 * 1024
  MaxEntries = 200

var ODir {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
var ONoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
proc openAt(fd: cint, path: cstring, flags: cint, mode: Mode): cint
  {.importc: "openat", header: "<fcntl.h>".}
proc fdOpenDir(fd: cint): ptr DIR {.importc: "fdopendir", header: "<dirent.h>".}
proc renameAt(fromFd: cint, fromName: cstring, toFd: cint, toName: cstring): cint
  {.importc: "renameat", header: "<stdio.h>".}
proc unlinkAt(fd: cint, name: cstring, flags: cint): cint
  {.importc: "unlinkat", header: "<unistd.h>".}
proc linkAt(oldFd: cint, oldName: cstring, newFd: cint, newName: cstring, flags: cint): cint
  {.importc: "linkat", header: "<unistd.h>".}

type
  Config = object
    root: string
    rootFd: cint
    writable: bool
    tasks: JsonNode
  ToolError = object of CatchableError
  FileData = object
    text: string
    stat: Stat

proc fail(message: string) {.noreturn.} =
  raise newException(ToolError, message)

proc checkedFd(fd: cint): cint =
  if fd < 0: fail("Path not accessible or disallowed")
  fd

proc stringArg(args: JsonNode, key: string): string =
  if args.kind != JObject or not args.hasKey(key) or args[key].kind != JString:
    fail("Expected string: " & key)
  args[key].getStr

proc segments(path: string; allowRoot = false): seq[string] =
  if allowRoot and path == ".": return @[]
  if path.len == 0 or path.len > 1024 or path[0] == '/' or
      '\x00' in path or '\\' in path or ':' in path:
    fail("Use a relative path inside the configured root")
  for part in path.split('/'):
    if part.len == 0 or part.len > 255 or part[0] == '.':
      fail("Empty, hidden or traversal path component")
    let lower = part.toLowerAscii()
    if lower in ["credentials.json", "kaggle.json", "id_rsa", "id_ed25519",
                 "token", "secrets.json"] or lower.endsWith(".pem") or
        lower.endsWith(".key"):
      fail("Sensitive filename is excluded")
    result.add part

proc dirAt(cfg: Config, parts: seq[string]): cint =
  result = checkedFd(openAt(cfg.rootFd, ".", O_RDONLY or ODir or ONoFollow or O_CLOEXEC, 0.Mode))
  try:
    for part in parts:
      let next = checkedFd(openAt(result, part.cstring,
        O_RDONLY or ODir or ONoFollow or O_CLOEXEC, 0.Mode))
      discard posix.close(result)
      result = next
  except CatchableError:
    discard posix.close(result)
    raise

proc parentAt(cfg: Config, path: string): tuple[fd: cint, name: string] =
  let parts = segments(path)
  (dirAt(cfg, parts[0 ..< parts.len - 1]), parts[^1])

proc readAt(fd: cint, name: string): FileData =
  let fileFd = checkedFd(openAt(fd, name.cstring,
    O_RDONLY or ONoFollow or O_NONBLOCK or O_CLOEXEC, 0.Mode))
  defer: discard posix.close(fileFd)
  if fstat(fileFd, result.stat) != 0 or not S_ISREG(result.stat.st_mode) or
      result.stat.st_nlink != 1 or result.stat.st_size < 0 or
      result.stat.st_size > MaxFile:
    fail("Only bounded regular files with one hardlink are allowed")
  var buffer: array[4096, char]
  while true:
    let n = posix.read(fileFd, addr buffer[0], buffer.len)
    if n == 0: break
    if n < 0:
      if errno == EINTR: continue
      fail("File read failed")
    if result.text.len + n > MaxFile: fail("File exceeds size limit")
    for i in 0 ..< n: result.text.add buffer[i]
  if validateUtf8(result.text) >= 0 or '\x00' in result.text:
    fail("Only UTF-8 text files are supported")

proc writeAll(fd: cint, data: string) =
  var offset = 0
  while offset < data.len:
    let n = posix.write(fd, unsafeAddr data[offset], data.len - offset)
    if n < 0 and errno == EINTR: continue
    if n <= 0: fail("File write failed")
    offset += n
  if fsync(fd) != 0: fail("File sync failed")

proc checkText(data: string) =
  if data.len > MaxFile or '\x00' in data or validateUtf8(data) >= 0:
    fail("Only bounded UTF-8 text is supported")

proc listDir(cfg: Config, path: string): JsonNode =
  let fd = dirAt(cfg, segments(path, true))
  let dir = fdOpenDir(fd)
  if dir == nil:
    discard posix.close(fd)
    fail("Unable to list directory")
  defer: discard closedir(dir)
  var names: seq[string]
  var truncated = false
  var scanned = 0
  while true:
    let e = readdir(dir)
    if e == nil: break
    inc scanned
    if scanned > 4096 or names.len >= MaxEntries:
      truncated = true
      break
    let name = $cast[cstring](addr e.d_name[0])
    if validateUtf8(name) >= 0: continue
    try:
      discard segments(name)
      names.add name
    except ToolError: discard
  names.sort()
  %*{"entries": names, "truncated": truncated}

proc createFile(cfg: Config, path, content: string): JsonNode =
  if not cfg.writable: fail("Write access disabled by operator")
  checkText(content)
  let (fd, name) = parentAt(cfg, path)
  defer: discard posix.close(fd)
  var temp = ".nim-commander-"
  for b in urandom(16): temp.add toHex(int(b), 2)
  let output = checkedFd(openAt(fd, temp.cstring,
    O_WRONLY or O_CREAT or O_EXCL or ONoFollow or O_CLOEXEC, 0o600.Mode))
  defer: discard posix.close(output)
  defer: discard unlinkAt(fd, temp.cstring, 0)
  writeAll(output, content)
  # linkat publishes a completed file without overwriting an existing name.
  if linkAt(fd, temp.cstring, fd, name.cstring, 0) != 0:
    fail("Destination already exists or is not writable")
  %*{"created": true, "bytes": content.len}

proc replaceFile(cfg: Config, path, expected, replacement: string): JsonNode =
  if not cfg.writable: fail("Write access disabled by operator")
  checkText(expected)
  checkText(replacement)
  let (fd, name) = parentAt(cfg, path)
  defer: discard posix.close(fd)
  let prior = readAt(fd, name)
  if prior.text != expected: fail("Conflict: file does not match expected content")
  var temp = ".nim-commander-"
  for b in urandom(16): temp.add toHex(int(b), 2)
  let output = checkedFd(openAt(fd, temp.cstring,
    O_WRONLY or O_CREAT or O_EXCL or ONoFollow or O_CLOEXEC, 0o600.Mode))
  defer: discard posix.close(output)
  var renamed = false
  defer:
    if not renamed: discard unlinkAt(fd, temp.cstring, 0)
  writeAll(output, replacement)
  if fchmod(output, prior.stat.st_mode and 0o777.Mode) != 0: fail("Cannot preserve file mode")
  let current = readAt(fd, name)
  if current.text != expected or current.stat.st_ino != prior.stat.st_ino or
      current.stat.st_dev != prior.stat.st_dev:
    fail("Conflict: file changed during replacement")
  if renameAt(fd, temp.cstring, fd, name.cstring) != 0: fail("Atomic replacement failed")
  renamed = true
  %*{"replaced": true, "bytes": replacement.len}

proc hostStats(): JsonNode =
  result = %*{"os": hostOS, "cpu": hostCPU, "nim": NimVersion}
  try:
    let mem = readFile("/proc/meminfo")
    var data = newJObject()
    for line in mem.splitLines():
      let parts = line.splitWhitespace()
      if parts.len == 3 and parts[2] == "kB" and
          parts[0] in ["MemTotal:", "MemAvailable:", "SwapTotal:", "SwapFree:"]:
        try:
          data[parts[0][0 ..< parts[0].len - 1]] = %parseBiggestUInt(parts[1])
        except ValueError: discard
    result["memory_kib"] = data
  except CatchableError: result["memory_kib"] = newJNull()
  for pair in [("uptime_seconds", "/proc/uptime"), ("load", "/proc/loadavg")]:
    try:
      let parts = readFile(pair[1]).splitWhitespace()
      if pair[0] == "uptime_seconds": result[pair[0]] = %parseFloat(parts[0])
      elif parts.len >= 3: result[pair[0]] = %parts[0..2]
      else: result[pair[0]] = newJNull()
    except CatchableError: result[pair[0]] = newJNull()

proc taskNames(cfg: Config): JsonNode =
  result = newJArray()
  for name, _ in cfg.tasks: result.add %name

proc runTask(cfg: Config, name: string): JsonNode =
  if not cfg.tasks.hasKey(name): fail("Task not approved in operator configuration")
  let task = cfg.tasks[name]
  let program = task.stringArg("program")
  if not program.isAbsolute or program.contains('\x00'):
    fail("Configured executable must be absolute")
  var args: seq[string]
  if task.hasKey("args"):
    if task["args"].kind != JArray: fail("Invalid operator configuration")
    for a in task["args"]:
      if a.kind != JString or '\x00' in a.getStr: fail("Invalid operator configuration")
      args.add a.getStr
  let timeoutMs = if task.hasKey("timeout_ms"): task["timeout_ms"].getInt else: 5000
  if timeoutMs < 100 or timeoutMs > 30000: fail("Invalid task timeout")
  let env = newStringTable("PATH", "/usr/bin:/bin", "LANG", "C.UTF-8", "HOME", cfg.root,
                           modeCaseSensitive)
  let p = startProcess(program, workingDir = cfg.root, args = args, env = env,
    options = {poStdErrToStdOut})
  var done = false
  defer:
    if not done:
      try: p.kill()
      except CatchableError: discard
    p.close()
  let fd = cint(p.outputHandle())
  let flags = fcntl(fd, F_GETFL)
  if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) != 0:
    fail("Cannot bound subprocess output")
  let start = getMonoTime()
  var output = ""
  var truncated = false
  var timedOut = false
  var ended = false
  var buffer: array[4096, char]
  while true:
    let n = posix.read(fd, addr buffer[0], buffer.len)
    if n > 0:
      let keep = min(n, MaxOutput - output.len)
      for i in 0 ..< keep: output.add buffer[i]
      if keep < n: truncated = true
    elif n == 0:
      ended = true
    elif errno notin [EAGAIN, EINTR]:
      fail("Subprocess output error")
    let rc = p.peekExitCode()
    if ended and rc != -1:
      done = true
      result = %*{"exit_code": rc, "timed_out": timedOut,
                  "output": output, "truncated": truncated}
      break
    if (getMonoTime() - start).inMilliseconds >= timeoutMs:
      timedOut = true
      if rc == -1: p.kill()
      let actual = p.waitForExit(1000)
      done = true
      result = %*{"exit_code": actual, "timed_out": true,
                  "output": output, "truncated": truncated}
      break
    if n <= 0: sleep(5)
  if validateUtf8(output) >= 0:
    result["output"] = %"Output is not UTF-8 text"

proc schema(properties: JsonNode; required: seq[string]): JsonNode =
  %*{"type": "object", "properties": properties, "required": required,
     "additionalProperties": false}

proc tool(name, description: string, inputs: JsonNode, readOnly: bool): JsonNode =
  %*{"name": name, "description": description, "inputSchema": inputs,
     "annotations": {"readOnlyHint": readOnly, "destructiveHint": not readOnly,
                     "openWorldHint": false}}

proc toolsList(cfg: Config): JsonNode =
  let path = %*{"path": {"type": "string"}}
  var tools = @[
    tool("host_stats", "Read real host uptime, RAM, swap and load", schema(%*{}, @[]), true),
    tool("list_directory", "List names inside configured workspace", schema(path, @["path"]), true),
    tool("read_file", "Read bounded UTF-8 file inside workspace", schema(path, @["path"]), true),
    tool("list_tasks", "List exact tasks approved by local operator", schema(%*{}, @[]), true)]
  if cfg.writable:
    tools.add tool("create_file", "Create new bounded UTF-8 file; never overwrite",
      schema(%*{"path": {"type":"string"}, "content": {"type":"string"}}, @["path","content"]), false)
    tools.add tool("replace_file", "Atomically replace file only if expected content matches",
      schema(%*{"path":{"type":"string"}, "expected":{"type":"string"}, "replacement":{"type":"string"}},
          @["path","expected","replacement"]), false)
  if cfg.tasks.len > 0:
    tools.add tool("run_task", "Run a preconfigured exact argv, no free-form command or extra arguments",
      schema(%*{"name":{"type":"string"}}, @["name"]), false)
  %*{"tools": tools}

proc validateArgs(args: JsonNode, keys: seq[string]) =
  if args.kind != JObject: fail("arguments must be an object")
  for key, _ in args:
    if key notin keys: fail("Unexpected argument")
  for key in keys: discard args.stringArg(key)

proc callTool(cfg: Config, name: string, args: JsonNode): JsonNode =
  case name
  of "host_stats":
    validateArgs(args, @[]); hostStats()
  of "list_directory":
    validateArgs(args, @["path"]); listDir(cfg, args.stringArg("path"))
  of "read_file":
    validateArgs(args, @["path"])
    let (fd, filename) = parentAt(cfg, args.stringArg("path"))
    defer: discard posix.close(fd)
    let data = readAt(fd, filename)
    %*{"text": data.text, "bytes": data.text.len}
  of "create_file":
    validateArgs(args, @["path", "content"])
    createFile(cfg, args.stringArg("path"), args.stringArg("content"))
  of "replace_file":
    validateArgs(args, @["path", "expected", "replacement"])
    replaceFile(cfg, args.stringArg("path"), args.stringArg("expected"), args.stringArg("replacement"))
  of "list_tasks":
    validateArgs(args, @[]); %*{"tasks": taskNames(cfg)}
  of "run_task":
    validateArgs(args, @["name"]); runTask(cfg, args.stringArg("name"))
  else: fail("Unknown tool")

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
  var cfg = Config(rootFd: -1, tasks: newJObject())
  var root = ""
  var configPath = ""
  for arg in commandLineParams():
    if arg.startsWith("--root="): root = arg[7..^1]
    elif arg == "--allow-write": cfg.writable = true
    elif arg.startsWith("--tasks="): configPath = arg[8..^1]
    elif arg == "--version": echo Version; return
    else: quit("Unknown argument; use --root=/path [--allow-write] [--tasks=/trusted/tasks.json]", 2)
  if root.len == 0: quit("Operator must choose --root", 2)
  if symlinkExists(root): quit("Root must not be a symbolic link", 2)
  cfg.root = expandFilename(root)
  if cfg.root == "/": quit("Use a dedicated root directory, never /", 2)
  cfg.rootFd = checkedFd(posix.open(cfg.root.cstring,
    O_RDONLY or ODir or ONoFollow or O_CLOEXEC))
  defer: discard posix.close(cfg.rootFd)
  if configPath.len > 0:
    configPath = expandFilename(configPath)
    if configPath == cfg.root or configPath.startsWith(cfg.root & "/"):
      quit("Keep operator task configuration outside the writable root", 2)
    if getFileSize(configPath) > MaxFile: quit("Task configuration too large", 2)
    cfg.tasks = parseJson(readFile(configPath))
    if cfg.tasks.kind != JObject: quit("Task configuration must be an object", 2)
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
