"""Exercise the local Codex app-server without a model turn or the user's configuration."""
import argparse
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import time

from test_mcp import (FOLDER_IDS, IMAGE_ACCESS, IMAGE_TOOL, MANIFEST, SOURCE_TERM, TOKEN_KEY, TOOLS,
                      TestIdentity, authorize, check_image, fingerprint, image_request, second_fixture)

SERVER = "paperisle"
DEADLINE = 30
MAX_FRAME = 4 * 1024 * 1024
CHUNK = 65536
HOME_KEY = "PAPERISLE_HOME"
CODEX_HOME = "CODEX_HOME"
TOKEN_FORWARDING = f'mcp_servers.{SERVER}.env_vars=["{TOKEN_KEY}"]'


class Codex:
    def __init__(self, options, cli, identity):
        # Forward only the variable name on argv. Its disposable value via env
        # never enters a CLI argument or a persistent client configuration.
        self.identity = identity
        env = {**options["env"], TOKEN_KEY: identity.token}
        self.proc = subprocess.Popen([cli, "-c", TOKEN_FORWARDING, "app-server"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                     bufsize=0, **{**options, "env": env})
        self.buffer = bytearray()
        self.seq = 0

    def receive(self, deadline):
        while b"\n" not in self.buffer:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.proc.stdout], [], [], left)[0]:
                raise TimeoutError("Codex did not answer within the test timeout")
            data = os.read(self.proc.stdout.fileno(), CHUNK)
            if not data:
                raise RuntimeError("Codex closed its output")
            self.buffer.extend(data)
            if len(self.buffer) > MAX_FRAME:
                raise ValueError("Codex frame too large")
        line, _, self.buffer = self.buffer.partition(b"\n")
        return json.loads(line)

    def rpc(self, method, params, notify=False):
        self.seq += 1
        request = {"method": method, "params": params}
        if not notify:
            request["id"] = self.seq
        packet = json.dumps(request, ensure_ascii=False).encode() + b"\n"
        assert self.proc.stdin.write(packet) == len(packet)
        if notify:
            return
        deadline = time.monotonic() + DEADLINE
        while True:
            reply = self.receive(deadline)
            if "method" in reply:
                assert "id" not in reply, "Unexpected interactive request"
                continue
            assert reply.get("id") == self.seq and "result" in reply, "Codex RPC failed"
            return reply["result"]

    def check(self, app_home, root):
        self.rpc("initialize", {"clientInfo": {"name": "paperisle_test", "version": "1"},
                                "capabilities": {"experimentalApi": True}})
        self.rpc("initialized", {}, notify=True)
        thread = self.rpc("thread/start", {"ephemeral": True, "cwd": str(app_home),
                                           "approvalPolicy": "never", "sandbox": "read-only"})
        key = thread["thread"]["id"]
        status = self.rpc("mcpServerStatus/list", {"threadId": key, "serverName": SERVER})["data"]
        assert len(status) == 1, "Codex did not discover the isolated registration"
        assert status[0]["name"] == SERVER and set(status[0]["tools"]) == TOOLS, "Missing tools"
        print("Codex discovered", len(TOOLS), "tools")

        def call(tool, *, denied=False, **arguments):
            result = self.rpc("mcpServer/tool/call", {"threadId": key, "server": SERVER,
                                                      "tool": tool, "arguments": arguments})
            if denied:
                assert result.get("isError") and len(result["content"]) == 1
                assert SOURCE_TERM not in result["content"][0]["text"]
                return
            assert not result.get("isError"), "Unexpected tool error"
            if tool == IMAGE_TOOL:
                return check_image(result["content"], arguments)
            assert len(result["content"]) == 1
            return json.loads(result["content"][0]["text"])

        def grant(entries):
            authorize(app_home, self.identity.record(entries))

        assert call("list_libraries")["total"] == 0
        manifest = json.loads((root / MANIFEST).read_bytes())
        book = manifest["id"]
        entry = {"id": book, "path": str(root)}
        grant([entry])
        assert call("list_libraries")["items"][0]["library_id"] == book
        roots = {f["id"] for f in manifest.get("folders", []) if not f.get("parentID")}
        folders = call("list_folders", library_id=book)
        assert folders["total"] == len(roots) and {item["folder_id"] for item in folders["items"]} == roots
        assert call("list_topics", library_id=book, limit=1)["next_offset"] == 1
        hit = call("search_knowledge", query=SOURCE_TERM)["items"][0]
        topic = {k: hit[k] for k in ("library_id", "topic_id", "revision")}
        note = call("get_topic", **topic)
        assert note["link"] == hit["link"] and note["text"]
        source = call("get_source", **topic, source_id=hit["source_id"], segment=hit["segment"])
        assert SOURCE_TERM in source["text"] and source["locator"] == hit["locator"]
        # Without restarting Codex, exclude a known topic and then grant just its folder.
        branch = hit["folder_id"]
        other = sorted(roots - {branch})
        assert branch in roots and other
        grant([{**entry, FOLDER_IDS: other}])
        assert call("search_knowledge", query=SOURCE_TERM)["total"] == 0
        assert {row["folder_id"] for row in call("list_folders", library_id=book)["items"]} == set(other)
        call("get_topic", **topic, denied=True)
        call("get_source", **topic, source_id=hit["source_id"], segment=hit["segment"], denied=True)
        grant([{**entry, FOLDER_IDS: [branch]}])
        assert call("list_libraries")["items"][0]["folder_count"] == 1
        assert call("get_topic", **topic) == note
        gallery = app_home / "同 ID 扫描库"
        scans = second_fixture(gallery, topic["topic_id"])
        before = fingerprint(gallery)
        image_entry = {"id": scans["id"], "path": str(gallery), FOLDER_IDS: [scans["folders"][0]["id"]]}
        scan = {"library_id": scans["id"], "topic_id": topic["topic_id"]}
        grant([image_entry])
        image = image_request(call("get_topic", **scan), enabled=False)
        call(IMAGE_TOOL, **image, denied=True)
        grant([{**image_entry, IMAGE_ACCESS: True}])
        assert image_request(call("get_topic", **scan), enabled=True) == image
        call(IMAGE_TOOL, **image)
        grant([])
        call(IMAGE_TOOL, **image, denied=True)
        assert fingerprint(gallery) == before
        assert call("search_knowledge", query=SOURCE_TERM)["total"] == 0
        authorize(app_home)
        call("list_libraries", denied=True)
        print("Codex MCP calls OK · default denial, discovery, citation, image preview, folder scope changes, old IDs, revocation")

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=DEADLINE)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise
        finally:
            self.proc.stdout.close()


def run(cli, helper, demo):
    with tempfile.TemporaryDirectory(prefix="paperisle-codex-") as directory:
        home = Path(directory).resolve()
        desktop, codex = home / "模拟资料", home / "isolated-codex"
        desktop.mkdir()
        temporary = home / "tmp"
        temporary.mkdir()
        codex.mkdir()
        root = desktop / demo.name
        shutil.copytree(demo, root, symlinks=True)
        before = fingerprint(root)
        options = dict(cwd=home, env={"HOME": str(home), CODEX_HOME: str(codex), "TMPDIR": str(temporary),
                                     "PATH": os.defpath, "LANG": "en_US.UTF-8"})
        subprocess.run([cli, "--version"], check=True, timeout=DEADLINE, **options)
        subprocess.run([cli, "mcp", "add", SERVER, "--env", f"{HOME_KEY}={desktop}", "--", helper],
                       check=True, timeout=DEADLINE, **options)
        identity = TestIdentity()
        authorize(desktop, identity.record([]))
        client = Codex(options, cli, identity)
        try:
            client.check(desktop, root)
        finally:
            client.close()
        assert before == fingerprint(root)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("example_library", type=Path)
    parser.add_argument("--codex", default=shutil.which("codex"))
    args = parser.parse_args()
    if not args.codex:
        parser.error("codex CLI required")
    run(Path(args.codex).resolve(strict=True), args.server.resolve(strict=True), args.example_library.resolve(strict=True))
