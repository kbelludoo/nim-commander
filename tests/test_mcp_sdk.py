"""Optional real-client integration test using official Python MCP SDK 1.x."""
import asyncio, json, pathlib, tempfile, importlib.metadata
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from test_support import BIN, EXPECTED_NIM
async def main():
    with tempfile.TemporaryDirectory(prefix="nimcmd-sdk-") as tmp:
        root=pathlib.Path(tmp)/"workspace";root.mkdir()
        cfg=pathlib.Path(tmp)/"tasks.json"
        cfg.write_text(json.dumps({"hello":{"program":"/usr/bin/printf","args":["%s","hello"]}}))
        server=StdioServerParameters(command=str(BIN),args=[f"--root={root}","--allow-write",f"--tasks={cfg}"])
        async with stdio_client(server) as (rx,tx):
            async with ClientSession(rx,tx) as client:
                result=await client.initialize()
                assert result.serverInfo.name=="nim-commander"
                listing=await client.list_tools()
                names={t.name for t in listing.tools};assert len(names)==7
                async def tool(name,**args):
                    v=await client.call_tool(name,args)
                    assert not v.isError,v
                    return json.loads(v.content[0].text)
                stats = await tool("host_stats")
                assert stats["memory_kib"]["MemTotal"] > 0
                assert stats["nim"] == EXPECTED_NIM, stats["nim"]
                assert (await tool("create_file",path="example.txt",content="MCP real"))["created"]
                assert (await tool("read_file",path="example.txt"))["text"]=="MCP real"
                assert (await tool("replace_file",path="example.txt",expected="MCP real",replacement="Nim MCP"))["replaced"]
                task=await client.call_tool("run_task",{"name":"hello"})
                assert not task.isError and json.loads(task.content[0].text)["output"]=="hello"
                denied=await client.call_tool("read_file",{"path":"../tasks.json"})
                assert denied.isError
                print("MCP SDK",importlib.metadata.version("mcp"),"protocol",result.protocolVersion,"tools",len(names),"integration PASS")
asyncio.run(main())
