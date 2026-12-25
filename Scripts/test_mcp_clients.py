"""Compare Python and optional TypeScript MCP clients using separate disposable grants.

Requires Python 3.11+ with mcp 2.3.0. --node-project points to a separate directory
with @modelcontextprotocol/client 2.5.0 in node_modules. No runtime installation.
"""
import argparse
import asyncio
from contextlib import asynccontextmanager
from importlib.metadata import version
import json
import os
from pathlib import Path
import shutil
import tempfile

from mcp import Client, StdioServerParameters
from test_mcp import (IMAGE_ACCESS, IMAGE_TOOL, LEGACY, MANIFEST, MODERN, TOKEN_KEY, TestIdentity,
                      RESPONSE_BYTES, SOURCE_TERM, TIMEOUT, TOOLS, TOPIC_TERM, authorize, check_image,
                      fingerprint, image_request, second_fixture)

MODES = {"legacy": LEGACY, "auto": MODERN}
SERVER = "paperisle-mcp"
TYPESCRIPT = "@modelcontextprotocol/client"
ADAPTER = Path(__file__).with_name("test_mcp_client.mjs")


@asynccontextmanager
async def node_client(project, server, env, mode):
    """Load JS dependencies from the isolated npm project, never a global installation."""
    if project is None:
        yield None
        return
    proc = await asyncio.create_subprocess_exec(
        "node", "--input-type=module", "--eval", ADAPTER.read_text(encoding="utf-8"),
        str(server), mode, cwd=project, env=env, stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE, limit=RESPONSE_BYTES)

    async def request(payload=None):
        async with asyncio.timeout(TIMEOUT):
            if payload is not None:
                proc.stdin.write(json.dumps(payload).encode() + b"\n")
                await proc.stdin.drain()
            line = await proc.stdout.readline()
            if not line:
                raise RuntimeError("TypeScript client exited before replying")
            return json.loads(line)

    try:
        yield request
    finally:
        proc.stdin.close()
        try:
            async with asyncio.timeout(TIMEOUT):
                code = await proc.wait()
        except TimeoutError:
            proc.kill()
            await proc.wait()
            raise
        assert code == 0, f"TypeScript client exited with {code}"


async def exercise(client, node, root, manifest, gallery, scans, expected, grant):
    assert client.protocol_version == expected and client.server_info.name == SERVER
    catalog = (await client.list_tools()).tools
    assert len(catalog) == len(TOOLS) and {tool.name for tool in catalog} == TOOLS
    assert all(tool.annotations.read_only_hint and not tool.annotations.destructive_hint for tool in catalog)
    if node:
        other = await node()
        assert other["version"] == expected and other["name"] == SERVER
        assert other["tools"] == [tool.model_dump(by_alias=True, exclude_none=True) for tool in catalog]

    async def call(name, *, denied=False, **arguments):
        result = await client.call_tool(name, arguments)
        assert result.is_error is denied
        if name == IMAGE_TOOL and not denied:
            blocks = [item.model_dump(mode="json", by_alias=True, exclude_none=True) for item in result.content]
            info = check_image(blocks, arguments)
            if node:
                reply = await node({"name": name, "arguments": arguments})
                assert reply["isError"] is False and check_image(reply["content"], arguments) == info
            return info
        assert len(result.content) == 1
        part = result.content[0]
        assert part.type == "text" and part.text and str(root.parent) not in part.text
        if node:
            reply = await node({"name": name, "arguments": arguments})
            assert reply["isError"] is denied and len(reply["content"]) == 1
            item = reply["content"][0]
            assert item["type"] == "text" and item["text"] == part.text
        if not denied:
            return json.loads(part.text)

    book = manifest["id"]
    assert (await call("list_libraries"))["items"] == []
    await call("list_topics", library_id=book, denied=True)
    grant([{"id": book, "path": str(root)}])
    assert (await call("list_libraries"))["items"][0]["library_id"] == book
    folders = await call("list_folders", library_id=book)
    roots = {f["id"] for f in manifest.get("folders", []) if not f.get("parentID")}
    assert {f["folder_id"] for f in folders["items"]} == roots
    first = await call("list_topics", library_id=book, limit=1)
    rest = await call("list_topics", library_id=book, offset=first["next_offset"])
    ids = {d["topic_id"] for d in first["items"] + rest["items"]}
    assert ids == {d["id"] for d in manifest["documents"]}
    title = (await call("search_knowledge", query=TOPIC_TERM))["items"][0]
    hit = (await call("search_knowledge", query=SOURCE_TERM, library_id=book,
                      folder_id=title["folder_id"]))["items"][0]
    assert hit["topic_id"] == title["topic_id"] and hit["library_id"] == book
    topic = {key: hit[key] for key in ("library_id", "topic_id", "revision")}
    note = await call("get_topic", **topic)
    assert note["link"] == hit["link"] and note["text"]
    original = dict(topic, source_id=hit["source_id"], segment=hit["segment"])
    source = await call("get_source", **original)
    assert SOURCE_TERM in source["text"] and source["locator"] == hit["locator"]
    gallery_entry = {"id": scans["id"], "path": str(gallery), IMAGE_ACCESS: True}
    grant([gallery_entry])
    scan = await call("get_topic", library_id=scans["id"], topic_id=scans["documents"][0]["id"])
    image = image_request(scan, enabled=True)
    await call(IMAGE_TOOL, **image)
    grant([])
    await call(IMAGE_TOOL, **image, denied=True)
    await call("get_source", **original, denied=True)
    await call("get_topic", **topic, denied=True)
    assert (await call("search_knowledge", query=SOURCE_TERM))["total"] == 0


async def run(server, demo, project):
    print("Python SDK", version("mcp"))
    if project:
        package = project / "node_modules" / TYPESCRIPT / "package.json"
        print("TypeScript SDK", json.loads(package.read_bytes())["version"])
    with tempfile.TemporaryDirectory(prefix="paperisle-sdk-") as folder:
        home = Path(folder).resolve()
        root = home / "示例 知识库"
        shutil.copytree(demo, root, symlinks=True)
        before = fingerprint(root)
        manifest = json.loads((root / MANIFEST).read_bytes())
        gallery = home / "同 ID 扫描库"
        scans = second_fixture(gallery, manifest["documents"][0]["id"])
        images_before = fingerprint(gallery)
        env = {"PAPERISLE_HOME": str(home), "HOME": str(home), "TMPDIR": str(home), "PATH": os.environ["PATH"]}
        for mode, expected in MODES.items():
            python_id = TestIdentity("Python SDK")
            node_id = TestIdentity("TypeScript SDK")

            def grant(entries):
                records = [python_id.record(entries)]
                if project:
                    records.append(node_id.record(entries))
                authorize(home, *records)

            grant([])
            params = StdioServerParameters(command=str(server), cwd=home, env={**env, TOKEN_KEY: python_id.token})
            async with node_client(project, server, {**env, TOKEN_KEY: node_id.token}, mode) as node:
                async with Client(params, mode=mode, read_timeout_seconds=TIMEOUT) as client:
                    await exercise(client, node, root, manifest, gallery, scans, expected, grant)
            assert fingerprint(root) == before and fingerprint(gallery) == images_before
            print(f"{expected} OK · {len(TOOLS)} read-only tools, pagination, source locator, image preview, "
                  "live revocation, clean shutdown, unchanged files")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("example_library", type=Path)
    parser.add_argument("--node-project", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Enable assertions when running SDK integration tests")
    if not args.server.is_file() or not os.access(args.server, os.X_OK):
        parser.error("Expected an executable helper")
    if not (args.example_library / MANIFEST).is_file():
        parser.error("Expected the bundled example library")
    if args.node_project and not (shutil.which("node") and
                                  (args.node_project / "node_modules" / TYPESCRIPT / "package.json").is_file()):
        parser.error("Expected Node and a local installation of " + TYPESCRIPT)
    asyncio.run(run(args.server.resolve(strict=True), args.example_library, args.node_project))
