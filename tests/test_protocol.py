#!/usr/bin/env python3
"""Independent end-to-end test: actual Nim server over MCP stdio."""
import json, os, pathlib, subprocess, tempfile, unittest
BIN = pathlib.Path(__file__).resolve().parents[1] / "nim-commander"
class Session:
    def __init__(self, root, writable=False, tasks=None):
        args=[str(BIN),f"--root={root}"]
        if writable: args.append("--allow-write")
        if tasks: args.append(f"--tasks={tasks}")
        self.p=subprocess.Popen(args, stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        self.seq=0
    def call(self, method, params=None):
        self.seq+=1
        req={"jsonrpc":"2.0","id":self.seq,"method":method}
        if params is not None:req["params"]=params
        self.p.stdin.write(json.dumps(req)+"\n");self.p.stdin.flush()
        line=self.p.stdout.readline()
        assert line, self.p.stderr.read()
        resp=json.loads(line);assert resp["id"]==self.seq and resp["jsonrpc"]=="2.0",resp
        return resp
    def init(self):
        r=self.call("initialize",{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}})
        assert r["result"]["protocolVersion"]=="2025-11-25"
        self.p.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');self.p.stdin.flush()
    def tool(self,tool_name,**args):
        return self.call("tools/call",{"name":tool_name,"arguments":args})["result"]
    def success(self,tool_name,**args):
        r=self.tool(tool_name,**args);assert not r["isError"],r
        return json.loads(r["content"][0]["text"])
    def close(self):
        self.p.stdin.close();self.p.wait(timeout=5)
        self.p.stdout.close();self.p.stderr.close()
class TestProtocol(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix="nimcommander-test-")
        self.base=pathlib.Path(self.temp.name);self.root=self.base/"workspace";self.root.mkdir()
        (self.root/"normal.txt").write_text("Olá Nim\n")
        (self.root/"nested").mkdir()
        (self.root/"nested"/"file.txt").write_text("inside")
        (self.base/"outside.txt").write_text("OUTSIDE NEVER READ")
        (self.root/"link").symlink_to(self.base/"outside.txt")
        (self.root/"dirlink").symlink_to(self.base, target_is_directory=True)
        os.link(self.base/"outside.txt",self.root/"hardlink")
        os.mkfifo(self.root/"fifo")
        (self.root/".env").write_text("SECRET")
        (self.root/"huge.txt").write_bytes(b"x"*(256*1024+1))
        (self.root/"binary.txt").write_bytes(b"\x00\xff")
        self.tasks=self.base/"tasks.json"
        self.tasks.write_text(json.dumps({
            "hello":{"program":"/usr/bin/printf","args":["%s","hello from task"],"timeout_ms":2000},
            "timeout":{"program":"/usr/bin/sleep","args":["2"],"timeout_ms":100},
            "output":{"program":"/usr/bin/yes","args":["fixed"],"timeout_ms":100},
            "env":{"program":"/usr/bin/env","args":[],"timeout_ms":2000}
        }))
        self.s=Session(self.root,True,self.tasks)
        self.s.init()
    def tearDown(self):
        self.s.close();self.temp.cleanup()
    def test_health(self):
        v=self.s.success("host_stats")
        self.assertEqual(v["nim"],"2.4.4")
        self.assertGreater(v["memory_kib"]["MemTotal"],0)
    def test_list_repeated(self):
        a=self.s.success("list_directory",path=".")["entries"]
        b=self.s.success("list_directory",path=".")["entries"]
        self.assertEqual(a,b);self.assertIn("normal.txt",a);self.assertNotIn(".env",a)
    def test_read(self):
        self.assertEqual(self.s.success("read_file",path="normal.txt")["text"],"Olá Nim\n")
        self.assertEqual(self.s.success("read_file",path="nested/file.txt")["text"],"inside")
    def test_path_rejection(self):
        for p in ["../outside.txt","/etc/passwd","nested/../../outside.txt","link","dirlink/outside.txt","hardlink","fifo",".env","binary.txt","huge.txt","nested//file.txt", "nested/./file.txt"]:
            with self.subTest(p=p):self.assertTrue(self.s.tool("read_file",path=p)["isError"])
    def test_create(self):
        self.assertTrue(self.s.success("create_file",path="new.txt",content="created")["created"])
        self.assertEqual((self.root/"new.txt").read_text(),"created")
        self.assertTrue(self.s.tool("create_file",path="new.txt",content="overwrite")["isError"])
        self.assertTrue(self.s.tool("create_file",path="dirlink/new.txt",content="outside")["isError"])
        self.assertFalse((self.base/"new.txt").exists())
    def test_replace(self):
        f=self.root/"normal.txt";f.chmod(0o640)
        self.assertTrue(self.s.success("replace_file",path="normal.txt",expected="Olá Nim\n",replacement="new")["replaced"])
        self.assertEqual(f.read_text(),"new")
        self.assertEqual(f.stat().st_mode & 0o777,0o640)
        self.assertTrue(self.s.tool("replace_file",path="normal.txt",expected="old",replacement="wrong")["isError"])
        self.assertEqual(f.read_text(),"new")
        self.assertTrue(self.s.tool("replace_file",path="link",expected="OUTSIDE NEVER READ",replacement="bad")["isError"])
        self.assertEqual((self.base/"outside.txt").read_text(),"OUTSIDE NEVER READ")
    def test_readonly(self):
        s=Session(self.root)
        try:
            s.init();names=[x["name"] for x in s.call("tools/list")["result"]["tools"]]
            self.assertNotIn("create_file",names);self.assertNotIn("run_task",names)
            self.assertTrue(s.tool("create_file",path="no.txt",content="x")["isError"])
        finally:s.close()
    def test_task_allowlist(self):
        self.assertEqual(self.s.success("run_task",name="hello")["output"],"hello from task")
        self.assertTrue(self.s.tool("run_task",name="arbitrary bash")["isError"])
        self.assertTrue(self.s.tool("run_task",name="hello",args=["unapproved"])["isError"])
        self.assertTrue(self.s.tool("run_command",command="printf bad")["isError"])
    def test_timeout(self):
        self.assertTrue(self.s.success("run_task",name="timeout")["timed_out"])
    def test_output_limit(self):
        r=self.s.success("run_task",name="output");self.assertTrue(r["timed_out"])
        self.assertLessEqual(len(r["output"]),65536)
        self.assertTrue(r["truncated"])
    def test_environment(self):
        r=self.s.success("run_task",name="env")["output"]
        self.assertNotIn("API_KEY=",r);self.assertNotIn("KAGGLE",r)
        self.assertIn("PATH=/usr/bin:/bin",r)
    def test_protocol_errors(self):
        self.assertEqual(self.s.call("unknown")["error"]["code"],-32601)
        self.s.p.stdin.write("{bad json}\n");self.s.p.stdin.flush()
        self.assertEqual(json.loads(self.s.p.stdout.readline())["error"]["code"],-32700)
        self.assertEqual(self.s.call("ping")["result"],{})
    def test_frame_limit(self):
        self.s.p.stdin.write('x'*(2*1024*1024+1)+'\n');self.s.p.stdin.flush()
        self.assertEqual(json.loads(self.s.p.stdout.readline())["error"]["code"],-32600)
        self.assertEqual(self.s.call("ping")["result"],{})
    def test_uninitialized(self):
        s=Session(self.root)
        try:self.assertEqual(s.call("tools/list")["error"]["code"],-32002)
        finally:s.close()
    def test_task_config_outside_root(self):
        f=self.root/"tasks.json";f.write_text("{}")
        p=subprocess.run([str(BIN),f"--root={self.root}",f"--tasks={f}"],input="",capture_output=True,text=True,timeout=5)
        self.assertNotEqual(p.returncode,0)
if __name__=="__main__":unittest.main(verbosity=2)
