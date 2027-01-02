# health_protocol.nim | Linux, Nim 2.4.4; OpenSSL3 and SQLite3.
import std/strutils
const
  Crypto = "libcrypto.so.3"
  Sqlite = "libsqlite3.so.0"
  ReqMagic = "NIMCMD1\0"
  RespMagic = "NIMRSP1\0"
  Device = "oracle-vps-demo1" # fixture only, exact 16 bytes
  ReqLen = 121
  RespLen = 161
  Limit = 10000
type
  ProtocolError = object of CatchableError
  Key = array[32, byte]
  Db = pointer
  Stmt = pointer
  ResultState = enum receipt = 1, executed = 2, failed = 3
  Sample = tuple[memKiB, uptimeSec: uint64]
  Provider = proc(): Sample
  Reply = tuple[received, result: string]
proc fail(s: string) {.noreturn.} = raise newException(ProtocolError,s)
proc EVP_PKEY_new_raw_public_key_ex(ctx: pointer, name, props: cstring, key: pointer, len: csize_t): pointer {.cdecl,importc,dynlib: Crypto.}
proc EVP_PKEY_new_raw_private_key_ex(ctx: pointer, name, props: cstring, key: pointer, len: csize_t): pointer {.cdecl,importc,dynlib: Crypto.}
proc EVP_PKEY_free(key: pointer) {.cdecl,importc,dynlib: Crypto.}
proc EVP_MD_CTX_new(): pointer {.cdecl,importc,dynlib: Crypto.}
proc EVP_MD_CTX_free(ctx: pointer) {.cdecl,importc,dynlib: Crypto.}
proc EVP_DigestVerifyInit(ctx, pctx, md, engine, key: pointer): cint {.cdecl,importc,dynlib: Crypto.}
proc EVP_DigestVerify(ctx,sig: pointer, siglen: csize_t, msg: pointer, msglen: csize_t): cint {.cdecl,importc,dynlib: Crypto.}
proc EVP_DigestSignInit(ctx,pctx,md,engine,key: pointer): cint {.cdecl,importc,dynlib: Crypto.}
proc EVP_DigestSign(ctx,sig: pointer,siglen: ptr csize_t,msg: pointer,msglen: csize_t): cint {.cdecl,importc,dynlib: Crypto.}
proc SHA256(msg: pointer,len: csize_t,outp: pointer): pointer {.cdecl,importc,dynlib: Crypto.}
proc sqlite3_open_v2(name: cstring, db: ptr Db, flags:cint,vfs:cstring):cint {.cdecl,importc,dynlib: Sqlite.}
proc sqlite3_close(db:Db):cint {.cdecl,importc,dynlib: Sqlite.}
proc sqlite3_exec(db:Db,sql:cstring,callback,arg,errmsg:pointer):cint {.cdecl,importc,dynlib:Sqlite.}
proc sqlite3_prepare_v2(db:Db,sql:cstring,n:cint,st:ptr Stmt,tail:pointer):cint {.cdecl,importc,dynlib:Sqlite.}
proc sqlite3_step(st:Stmt):cint {.cdecl,importc,dynlib:Sqlite.}
proc sqlite3_column_int64(st:Stmt,col:cint):int64 {.cdecl,importc,dynlib:Sqlite.}
proc sqlite3_finalize(st:Stmt):cint {.cdecl,importc,dynlib:Sqlite.}
proc sqlite3_changes(db:Db):cint {.cdecl,importc,dynlib:Sqlite.}
proc sqlite3_busy_timeout(db:Db,ms:cint):cint {.cdecl,importc,dynlib:Sqlite.}
proc verify(key: Key; body,sig: string): bool =
  if body.len == 0 or sig.len != 64: return false
  let k=EVP_PKEY_new_raw_public_key_ex(nil,"ED25519",nil,unsafeAddr key[0],32)
  if k==nil: return false
  defer: EVP_PKEY_free(k)
  let c=EVP_MD_CTX_new()
  if c==nil:return false
  defer: EVP_MD_CTX_free(c)
  EVP_DigestVerifyInit(c,nil,nil,nil,k)==1 and EVP_DigestVerify(c,unsafeAddr sig[0],64,unsafeAddr body[0],body.len.csize_t)==1
proc sign(key: Key; body:string):string =
  let k=EVP_PKEY_new_raw_private_key_ex(nil,"ED25519",nil,unsafeAddr key[0],32)
  if k==nil:fail("sign-key")
  defer:EVP_PKEY_free(k)
  let c=EVP_MD_CTX_new()
  if c==nil:fail("sign-ctx")
  defer:EVP_MD_CTX_free(c)
  result=newString(64)
  var sz:csize_t=64
  if EVP_DigestSignInit(c,nil,nil,nil,k)!=1 or EVP_DigestSign(c,addr result[0],addr sz,unsafeAddr body[0],body.len.csize_t)!=1 or sz!=64:fail("sign")
proc digest(s:string):string =
  result=newString(32)
  if SHA256(unsafeAddr s[0],s.len.csize_t,addr result[0])==nil: fail("hash")
proc u64be(s:string, p:int):uint64 =
  for i in p..<p+8: result=(result shl 8) or uint64(ord(s[i]))
proc put(s:var string,n:uint64) =
  for j in countdown(7,0):s.add char((n shr (j*8)) and 255)
proc sqlHex(s:string):string =
  result="X'"
  for ch in s:result.add toHex(ord(ch),2)
  result.add "'"
proc exec(db:Db,s:string) =
  if sqlite3_exec(db,s.cstring,nil,nil,nil)!=0:fail("ledger")
proc get(db:Db,s:string):int64 =
  var st:Stmt
  if sqlite3_prepare_v2(db,s.cstring,-1,addr st,nil)!=0:fail("ledger")
  defer:discard sqlite3_finalize(st)
  if sqlite3_step(st)!=100:fail("ledger")
  result=sqlite3_column_int64(st,0)
proc openExisting(path:string):Db =
  # No SQLITE_OPEN_CREATE; bootstrap is separately authorized, never runtime.
  if sqlite3_open_v2(path.cstring,addr result,2,nil)!=0:
    if result!=nil:discard sqlite3_close(result)
    fail("ledger-missing")
  try:
    discard sqlite3_busy_timeout(result,2000)
    exec(result,"PRAGMA trusted_schema=OFF; PRAGMA synchronous=FULL;")
    if get(result,"SELECT count(*) FROM clock WHERE singleton=1")!=1:fail("ledger-schema")
    if get(result,"SELECT count(*) FROM receipt")<0:fail("ledger-schema")
  except CatchableError:
    discard sqlite3_close(result)
    raise
proc response(req:string; state:ResultState; now:uint64; values:Sample; key:Key):string =
  var body=RespMagic & Device & req[41..<57] & digest(req)
  body.add char(ord(state))
  body.put(now)
  body.put(values.memKiB)
  body.put(values.uptimeSec)
  body & sign(key,body)
proc verifyResponse(frame,req:string; key:Key):bool =
  if frame.len!=RespLen or req.len!=ReqLen:return false
  let body=frame[0..<97]
  if not verify(key,body,frame[97..<161]):return false
  if body[0..<8]!=RespMagic or body[8..<24]!=Device or body[24..<40]!=req[41..<57] or body[40..<72]!=digest(req):return false
  let state=ord(body[72])
  if state notin {1,2,3}:return false
  if state!=2 and (u64be(body,81)!=0 or u64be(body,89)!=0):return false
  true
proc process(db:Db; req:string; now:uint64; controllerPk,deviceSeed:Key; provider:Provider):Reply =
  if req.len!=ReqLen:fail("malformed")
  let body=req[0..<57]
  if not verify(controllerPk,body,req[57..<121]):fail("signature")
  if body[0..<8]!=ReqMagic:fail("version")
  if body[8..<24]!=Device:fail("device")
  if ord(body[24])!=1:fail("action")
  let issued=u64be(body,25)
  let expires=u64be(body,33)
  if now>uint64(high(int64))-5 or expires<=issued or expires-issued>120 or issued>now+5 or now>=expires:fail("time")
  let nonce=body[41..<57]
  if nonce==repeat('\0',16):fail("nonce")
  let n=sqlHex(nonce)
  exec(db,"BEGIN IMMEDIATE")
  try:
    if now<uint64(get(db,"SELECT seen FROM clock WHERE singleton=1")):fail("clock")
    if get(db,"SELECT count(*) FROM receipt WHERE nonce=" & n)!=0:fail("duplicate")
    if get(db,"SELECT count(*) FROM receipt")>=Limit:fail("ledger-full")
    # Signed receipt persisted before dispatch; not execution proof.
    result.received=response(req,receipt,now,(0'u64,0'u64),deviceSeed)
    exec(db,"INSERT INTO receipt(nonce,request,state,received) VALUES(" & n & "," & sqlHex(req) & ",1," & sqlHex(result.received) & ")")
    exec(db,"UPDATE clock SET seen=" & $now & " WHERE singleton=1")
    exec(db,"COMMIT")
  except CatchableError:
    try: exec(db,"ROLLBACK")
    except ProtocolError: discard
    raise
  var sample:Sample
  var state=executed
  try: sample=provider()
  except CatchableError:
    state=failed
    sample=(0'u64,0'u64)
  # Sign and persist final separately; failure leaves ambiguous RECEIVED, never retry.
  let final=response(req,state,now,sample,deviceSeed)
  exec(db,"BEGIN IMMEDIATE")
  try:
    exec(db,"UPDATE receipt SET state=" & $ord(state) & ",result=" & sqlHex(final) & " WHERE nonce=" & n & " AND state=1")
    if sqlite3_changes(db)!=1:fail("ledger-state")
    exec(db,"COMMIT")
    result.result=final
  except CatchableError:
    try:exec(db,"ROLLBACK")
    except ProtocolError:discard
    raise
# Explicit bootstrap schema, not called by process:
const Schema* = "CREATE TABLE receipt(nonce BLOB PRIMARY KEY CHECK(length(nonce)=16),request BLOB NOT NULL CHECK(length(request)=121),state INTEGER NOT NULL CHECK(state IN(1,2,3)),received BLOB NOT NULL CHECK(length(received)=161),result BLOB CHECK(result IS NULL OR length(result)=161)); CREATE TABLE clock(singleton INTEGER PRIMARY KEY CHECK(singleton=1),seen INTEGER NOT NULL CHECK(seen>=0)); INSERT INTO clock VALUES(1,0);"
when isMainModule:
  import std/os
  proc EVP_PKEY_get_raw_public_key(key,outp:pointer,len:ptr csize_t):cint {.cdecl,importc,dynlib:Crypto.}
  proc pub(seed:Key):Key =
    let k=EVP_PKEY_new_raw_private_key_ex(nil,"ED25519",nil,unsafeAddr seed[0],32)
    if k==nil:fail("fixture-key")
    defer:EVP_PKEY_free(k)
    var size:csize_t=32
    doAssert EVP_PKEY_get_raw_public_key(k,addr result[0],addr size)==1 and size==32
  # Public, deterministic test vectors only; never production credentials.
  var controllerSeed, deviceSeed:Key
  controllerSeed[0]=1
  deviceSeed[0]=2
  let cpk=pub(controllerSeed)
  let dpk=pub(deviceSeed)
  const now=2_000_000_000'u64
  proc request(id:int; target=Device; action=1; issued=now-1; expiry=now+30; magic=ReqMagic):string =
    var body=magic & target
    body.add char(action)
    body.put issued
    body.put expiry
    body.add repeat('\0',15)
    body.add char(id)
    body & sign(controllerSeed,body)
  var calls=0
  proc fixture():Sample =
    inc calls
    (123'u64,456'u64)
  proc crashFixture():Sample = quit(17)
  proc failFixture():Sample = fail("fixture-failure")
  proc reject(db:Db; r,reason:string; t=now) =
    var rejected=false
    try:discard process(db,r,t,cpk,deviceSeed,fixture)
    except ProtocolError as e: rejected=e.msg==reason
    doAssert rejected,reason
  doAssert paramCount()==2
  let mode=paramStr(1)
  let path=paramStr(2)
  if mode=="init":
    doAssert not fileExists(path)
    var db:Db
    doAssert sqlite3_open_v2(path.cstring,addr db,6,nil)==0
    exec(db,"PRAGMA synchronous=FULL;" & Schema)
    discard sqlite3_close(db)
  elif mode=="test":
    let db=openExisting(path)
    defer:discard sqlite3_close(db)
    let r=request(1)
    let pair=process(db,r,now,cpk,deviceSeed,fixture)
    doAssert calls==1 and verifyResponse(pair.received,r,dpk) and verifyResponse(pair.result,r,dpk)
    doAssert ord(pair.received[72])==1 and ord(pair.result[72])==2
    doAssert u64be(pair.result,81)==123 and u64be(pair.result,89)==456
    doAssert not verifyResponse(pair.result,request(2),dpk)
    doAssert not verifyResponse(pair.result,r,cpk)
    var broken=pair.result
    broken[90]=char(ord(broken[90]) xor 1)
    doAssert not verifyResponse(broken,r,dpk)
    reject(db,r,"duplicate")
    var bad=r
    bad[^1]=char(ord(bad[^1]) xor 1)
    reject(db,bad,"signature")
    reject(db,r & "X","malformed")
    reject(db,request(2,target="wrong-device-001"),"device")
    reject(db,request(2,action=255),"action")
    reject(db,request(2,expiry=now),"time")
    reject(db,request(2,issued=now+6),"time")
    reject(db,request(2,expiry=now+120),"time")
    reject(db,request(2,magic="NIMCMD2\0"),"version")
    reject(db,request(0),"nonce")
    reject(db,request(2),"clock",now-1)
    let f=process(db,request(3),now,cpk,deviceSeed,failFixture)
    doAssert verifyResponse(f.result,request(3),dpk) and ord(f.result[72])==3
    reject(db,request(3),"duplicate")
    doAssert calls==1
    echo "PASS normal + adversarial; one dispatch"
  elif mode=="crash":
    let db=openExisting(path)
    discard process(db,request(4),now,cpk,deviceSeed,crashFixture)
    doAssert false
  elif mode=="reopen":
    let db=openExisting(path)
    defer:discard sqlite3_close(db)
    reject(db,request(1),"duplicate")
    reject(db,request(3),"duplicate")
    reject(db,request(4),"duplicate")
    doAssert get(db,"SELECT state FROM receipt WHERE nonce=" & sqlHex(request(4)[41..<57]))==1
    doAssert calls==0
    echo "PASS restart + crash receipt durable; no redispatch"
  else:quit(2)
