"""Black-box stdio checks against an isolated copy of the bundled demo, never the user's grants."""
import argparse
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import uuid

LEGACY = "2025-11-25"
MODERN = "2026-07-28"
RPC = "2.0"
INVALID_PARAMS = -32602
TIMEOUT = 12
AUTH_FILE = "mcp-access.json"
TOOLS = {"list_libraries", "list_topics", "search_knowledge", "get_topic", "get_source"}
MODERN_META = {
    "io.modelcontextprotocol/protocolVersion": MODERN,
    "io.modelcontextprotocol/clientCapabilities": {},
}


class Client:
    def __init__(self, server, home):
        self.proc = subprocess.Popen(
            [server], env={**os.environ, "PAPERISLE_HOME": str(home)}, cwd=home,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0,
        )
        self.seq = 0

    def send(self, data):
        self.proc.stdin.write(data + b"\n")
        self.proc.stdin.flush()

    def receive(self):
        assert select.select([self.proc.stdout], [], [], TIMEOUT)[0], "stdio timed out"
        data = self.proc.stdout.readline()
        assert data, "stdout stopped before responding"
        return json.loads(data)

    def request(self, method, params=None, error=None):
        self.seq += 1
        self.send(json.dumps({"jsonrpc": RPC, "id": self.seq, "method": method, "params": params or {}},
                             ensure_ascii=False).encode())
        response = self.receive()
        assert response["id"] == self.seq and response["jsonrpc"] == RPC
        if error:
            assert response.get("error", {}).get("code") == error, response
            return response["error"]
        assert "result" in response, response
        return response["result"]

    def invoke(self, name, args=None, *, unknown=False, invalid=False, denied=False):
        response = self.request("tools/call", {"name": name, "arguments": args or {}},
                                INVALID_PARAMS if unknown else None)
        if unknown:
            return
        assert response["isError"] is (denied or invalid), response
        text = response["content"][0]["text"]
        if denied or invalid:
            return
        return json.loads(text)

    def close(self):
        self.proc.stdin.close()
        try:
            assert self.proc.wait(TIMEOUT) == 0
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise
        finally:
            self.proc.stdout.close()


def verify(client, fixture, home):
    def grant(entries):
        path = home / AUTH_FILE
        path.write_text(json.dumps(entries), encoding="utf-8")
        path.chmod(0o600)

    client.send(b"{")
    assert client.receive()["error"]["code"] == -32700
    client.send(b" " * 70000)
    assert client.receive()["error"]["code"] == -32700
    client.request("tools/list", error=-32600)
    client.request("server/discover", {"_meta": {}}, INVALID_PARAMS)
    unknown = {**MODERN_META, "io.modelcontextprotocol/protocolVersion": "1990-01-01"}
    client.request("server/discover", {"_meta": unknown}, -32022)
    discovered = client.request("server/discover", {"_meta": MODERN_META})
    assert discovered["resultType"] == "complete" and MODERN in discovered["supportedVersions"]
    modern_tools = client.request("tools/list", {"_meta": MODERN_META})
    assert {tool["name"] for tool in modern_tools["tools"]} == TOOLS
    client.request("ping")
    init = client.request("initialize", {"protocolVersion": LEGACY, "capabilities": {},
                                        "clientInfo": {"name": "PaperIsleUI", "version": "test"}})
    assert init["protocolVersion"] == LEGACY and "tools" in init["capabilities"]
    client.send(json.dumps({"jsonrpc": RPC, "method": "notifications/initialized"}).encode())
    listed = client.request("tools/list")["tools"]
    assert {tool["name"] for tool in listed} == TOOLS
    assert all(tool["annotations"]["readOnlyHint"] for tool in listed)
    assert client.invoke("list_libraries")["items"] == []
    client.invoke("write_file", unknown=True)
    for malformed in ({"query": " "}, {"query": "字" * 121}, {"query": "x", "offset": -1},
                      {"query": "x", "limit": 0}, {"query": "x", "limit": True},
                      {"query": "x", "path": "/tmp"}, {"query": "x", "library_id": "../x"}):
        client.invoke("search_knowledge", malformed, invalid=True)

    manifest_path = fixture / "paperisle.json"
    manifest = json.loads(manifest_path.read_bytes())
    book_id = manifest["id"]
    library = {"library_id": book_id}
    entry = {"id": book_id, "path": str(fixture)}
    client.invoke("list_topics", library, denied=True)
    grant([entry])
    listed = client.invoke("list_libraries")
    assert listed["items"][0]["library_id"] == book_id and str(fixture) not in json.dumps(listed)
    assert listed["items"][0]["count"] == len(manifest["documents"])
    page = client.invoke("list_topics", {**library, "limit": 1})
    assert len(page["items"]) == 1 and page["next_offset"] == 1
    results = client.invoke("search_knowledge", {"query": "日志断流"})
    assert results["total"] == 1
    hit = results["items"][0]
    topic = {**library, "topic_id": hit["topic_id"]}
    first = client.invoke("get_topic", {**topic, "length": 4})
    assert len(first["text"]) == first["next_offset"] == 4
    rest = client.invoke("get_topic", {**topic, "offset": first["next_offset"]})
    assert first["text"] + rest["text"] == client.invoke("get_topic", topic)["text"]
    source_hit = client.invoke("search_knowledge", {"query": "14:36"})["items"][0]
    original = {**topic, "source_id": source_hit["source_id"], "segment": source_hit["segment"]}
    source = client.invoke("get_source", original)
    assert "14:36" in source["text"] and source["locator"] == source_hit["locator"]
    client.invoke("get_source", {**original, "segment": 0}, invalid=True)
    client.invoke("get_source", {**original, "segment": source["segments"] + 1}, denied=True)
    client.invoke("get_topic", {**topic, "library_id": str(uuid.uuid4())}, denied=True)
    client.invoke("get_topic", {**topic, "path": "paperisle.json"}, invalid=True)
    assert client.invoke("search_knowledge", {"query": str(uuid.uuid4())})["total"] == 0

    grant([])
    assert client.invoke("list_topics")["items"] == []
    client.invoke("get_source", original, denied=True)
    client.invoke("get_topic", topic, denied=True)
    grant([entry])
    manifest["id"] = str(uuid.uuid4())
    manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
    assert client.invoke("list_libraries")["unavailable_libraries"] == 1
    client.invoke("get_topic", topic, denied=True)
    grant([entry, entry])
    client.invoke("list_libraries", denied=True)
    print("MCP stdio OK · discovery, handshake, tools, paging, citations, denial, revocation and identity")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("example_library", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="isle-mcp-") as location:
        # Match Foundation's standardizedFileURL, which removes Darwin's /private alias.
        home = Path(location).absolute()
        if home.parts[:2] == ("/", "private"):
            alias = Path("/", *home.parts[2:])
            if alias.exists() and alias.samefile(home):
                home = alias
        fixture = home / "示例"
        shutil.copytree(args.example_library, fixture, symlinks=True)
        manifest = fixture / "paperisle.json"
        if not manifest.is_file() or manifest.is_symlink():
            raise ValueError("Expected a local demo with a regular manifest")
        manifest.chmod(0o600)
        client = Client(args.server.resolve(strict=True), home)
        try:
            verify(client, fixture, home)
        finally:
            client.close()


if __name__ == "__main__":
    main()
