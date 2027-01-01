"""Black-box MCP checks in a temporary PAPERISLE_HOME using the bundled guide."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import random
import secrets
import select
import shutil
import stat
import struct
import subprocess
import tempfile
import time
import uuid
import zlib

RPC = "2.0"
LEGACY = "2025-11-25"
MODERN = "2026-07-28"
VERSION_KEY = "io.modelcontextprotocol/protocolVersion"
MODERN_META = {VERSION_KEY: MODERN, "io.modelcontextprotocol/clientCapabilities": {}}
HELPER_VERSION = "2.0.0"
CATALOG_TTL_MS, CATALOG_SCOPE = 0, "private"
PARSE_ERROR, INVALID_REQUEST, INVALID_PARAMS, UNSUPPORTED = -32700, -32600, -32602, -32022
TIMEOUT = 15
LINE_BYTES = 64 * 1024
TEXT_FRAME_BYTES = 128 * 1024
IMAGE_BYTES = 768 * 1024
RESPONSE_BYTES = TEXT_FRAME_BYTES + ((IMAGE_BYTES + 2) // 3) * 4
MAX_QUERY = 120
AUTH_FILE = "mcp-access.json"
AUTH_SCHEMA = 2
TOKEN_KEY = "PAPERISLE_MCP_TOKEN"
TOKEN_BYTES = 32
TEST_NAME = "测试端"
AUDIT_FILE = Path("MCPAudit") / "events.json"
AUDIT_FIELDS = {"id", "date", "tool", "outcome"}
AUDIT_MAX_EVENTS = 200
FOLDER_IDS = "folderIDs"
IMAGE_ACCESS = "imagePreviews"
PRIVATE_MODE = stat.S_IRUSR | stat.S_IWUSR
MANIFEST = "paperisle.json"
IMAGE_TOOL = "get_image"
TOOLS = {"list_libraries", "list_folders", "list_topics", "search_knowledge", "get_topic", "get_source", IMAGE_TOOL}
NOTE_TOOLS = {"list_note_targets", "submit_note_proposal"}
FILTERS = {"tags", "modified_from", "modified_before"}
DEMO_CHECKS = json.loads((Path(__file__).resolve().parents[1] / "Config" / "DemoChecks.json").read_text(encoding="utf-8"))
if (not isinstance(DEMO_CHECKS, dict) or set(DEMO_CHECKS) != {"title", "source", "body", "attribute", "filename"}
        or not all(isinstance(term, str) and term.strip() == term and 0 < len(term) <= MAX_QUERY
                   and term.isprintable() for term in DEMO_CHECKS.values())):
    raise ValueError("Invalid sample search checks")
TOPIC_TERM = DEMO_CHECKS["title"]
SOURCE_TERM = DEMO_CHECKS["source"]
SCAN_SCHEMA = 5
PRIVATE_TERM = "仅见于第二个库"
SCAN_NAME = "无文字层.pdf"
IMAGE_NAME = "示意图.png"
IMAGE_SIZE = (384, 256)
IMAGE_SEED = 582
RGB_BYTES = 3
PRIVATE_METADATA = b"paperisle-test-private-metadata"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
SIGNATURES = {"image/png": PNG_SIGNATURE, "image/jpeg": b"\xff\xd8\xff"}
DECODER = "/usr/bin/sips"


def uid():
    return str(uuid.uuid4()).upper()


def scoped(entries):
    return [dict(item, scope="folders" if FOLDER_IDS in item else "whole") for item in entries]


class TestIdentity:
    """One synthetic credential per process profile. Never use the caller's token."""
    def __init__(self, name=TEST_NAME):
        self.name = name
        self.id = uid()
        self.token = secrets.token_hex(TOKEN_BYTES)

    def record(self, grants):
        digest = hashlib.sha256(self.token.encode("utf-8")).hexdigest()
        return dict(id=self.id, name=self.name, digest=digest, revision=uid(), grants=scoped(grants))


def replace_registry(home, value):
    # Model desktop publication, including replacement when only scope changes.
    with tempfile.NamedTemporaryFile(dir=home, delete=False, mode="w", encoding="utf-8") as output:
        json.dump(value, output)
        os.fchmod(output.fileno(), PRIVATE_MODE)
    os.replace(output.name, home / AUTH_FILE)


def authorize(home, *records, pending=()):
    replace_registry(home, dict(schema=AUTH_SCHEMA, pending=scoped(pending), clients=records))


def fingerprint(root):
    """Check names, contents, file modes and last writes, including unexpected side files."""
    result = {}
    for item in root.rglob("*"):
        if item.is_symlink() or not (item.is_dir() or item.is_file()):
            raise ValueError("Fixture must contain only ordinary files and folders")
        info = item.stat()
        checksum = hashlib.sha256(item.read_bytes()).digest() if item.is_file() else None
        result[item.relative_to(root)] = (info.st_mode, info.st_mtime_ns, checksum)
    return result


def sample_png():
    """A generated RGB fixture with a marker that must not survive preview encoding."""
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    width, height = IMAGE_SIZE
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    # Low-compressibility pixels exercise replies that exceed the old text-only frame limit.
    pixels = random.Random(IMAGE_SEED)
    rows = b"".join(b"\x00" + pixels.randbytes(width * RGB_BYTES) for _ in range(height))
    return (PNG_SIGNATURE + chunk(b"IHDR", header) + chunk(b"tEXt", b"Comment\0" + PRIVATE_METADATA)
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


SAMPLE_PNG = sample_png()
IMAGE_DIGEST = hashlib.sha256(SAMPLE_PNG).hexdigest()
PRIVATE_BODY = f"甲𠮷e\u0301乙\n{PRIVATE_TERM}\n\n![示意图](../Sources/{IMAGE_DIGEST}.png)"


def image_request(note, *, enabled):
    """Discover the image only through the public source list, as a client would."""
    scan, picture = note["sources"]
    assert scan["name"] == SCAN_NAME and "image_preview" not in scan
    assert picture["name"] == IMAGE_NAME and picture["segments"] == 0 and picture["image_preview"] is enabled
    assert note["image_count"] == 1 and picture["markdown_path"] == f"../Sources/{IMAGE_DIGEST}.png"
    assert picture["markdown_path"] in note["text"]
    return {key: note[key] for key in ("library_id", "topic_id", "revision")} | {"source_id": picture["source_id"]}


def check_image(content, arguments):
    """Require an actual decodable MCP image, not a text URL or the source file bytes."""
    description, preview = content
    assert description["type"] == "text" and preview["type"] == "image"
    info = json.loads(description["text"])
    assert all(info[key] == value for key, value in arguments.items())
    assert info["name"] == IMAGE_NAME and info["link"] == (
        f"paperisle://document/{info['library_id']}/{info['topic_id']}")
    assert (info["width"], info["height"]) == IMAGE_SIZE
    mime = preview["mimeType"]
    assert mime in SIGNATURES and mime == info["mime_type"]
    raw = base64.b64decode(preview["data"], validate=True)
    assert raw.startswith(SIGNATURES[mime]) and len(raw) <= IMAGE_BYTES
    assert PRIVATE_METADATA not in raw and PRIVATE_METADATA.decode() not in description["text"]
    with tempfile.TemporaryDirectory(prefix="isle-preview-") as temp:
        source, decoded = Path(temp) / "preview", Path(temp) / "decoded.png"
        source.write_bytes(raw)
        subprocess.run([DECODER, "-s", "format", "png", source, "--out", decoded],
                       check=True, capture_output=True, timeout=TIMEOUT)
        image = decoded.read_bytes()
        assert image.startswith(PNG_SIGNATURE) and struct.unpack_from(">II", image, 16) == IMAGE_SIZE
    return info


class Client:
    def __init__(self, server, home, token):
        self.server = server
        self.home = home
        env = {"PAPERISLE_HOME": str(home), "HOME": str(home), "TMPDIR": str(home), "PATH": os.defpath}
        if token is not None:
            env[TOKEN_KEY] = token
        self._token = token
        self.proc = subprocess.Popen(
            [server], env=env, cwd=home,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0,
        )
        self.seq = 0
        self.frames = 0
        self.pending = bytearray()

    def send(self, data):
        self.frames += 1
        remaining = memoryview(data + b"\n")
        while remaining:
            sent = self.proc.stdin.write(remaining)
            assert sent, "stdin stopped accepting requests"
            remaining = remaining[sent:]

    def receive(self):
        deadline = time.monotonic() + TIMEOUT
        while b"\n" not in self.pending:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([self.proc.stdout], [], [], remaining)[0], "stdio timed out"
            chunk = os.read(self.proc.stdout.fileno(), RESPONSE_BYTES)
            assert chunk, "stdout stopped before responding"
            self.pending.extend(chunk)
            assert len(self.pending) <= RESPONSE_BYTES or b"\n" in self.pending, "oversize JSON reply"
        data, _, self.pending = self.pending.partition(b"\n")
        assert len(data) <= RESPONSE_BYTES, "oversize JSON reply"
        if self._token:
            assert self._token.encode() not in data, "credential leaked into RPC response"
        response = json.loads(data)
        assert response["jsonrpc"] == RPC
        if len(data) > TEXT_FRAME_BYTES:
            assert any(block.get("type") == "image" for block in response["result"]["content"])
        assert str(self.home) not in json.dumps(response, ensure_ascii=False).replace(r"\/", "/")
        return response

    def request(self, method, params=None, error=None):
        self.seq += 1
        self.send(json.dumps({"jsonrpc": RPC, "id": self.seq, "method": method,
                              "params": {} if params is None else params}, ensure_ascii=False).encode())
        response = self.receive()
        assert response["id"] == self.seq
        if error is not None:
            assert response["error"]["code"] == error, "unexpected protocol error"
            return response["error"]
        assert "result" in response and "error" not in response, "missing protocol result"
        return response["result"]

    def invoke(self, name, args=None, *, denied=False, modern=False):
        payload = {"name": name, "arguments": args or {}}
        if modern:
            payload["_meta"] = MODERN_META
        response = self.request("tools/call", payload)
        assert response["isError"] is denied, f"unexpected error state for {name}"
        content = response["content"]
        if name == IMAGE_TOOL and not denied:
            return check_image(content, args)
        assert len(content) == 1 and content[0]["type"] == "text"
        text = content[0]["text"]
        if denied:
            assert text and PRIVATE_TERM not in text and SOURCE_TERM not in text
            return text
        return json.loads(text)

    def close(self):
        self.proc.stdin.close()
        try:
            assert self.proc.wait(TIMEOUT) == 0
            assert not self.pending and not self.proc.stdout.read(), "unexpected protocol output"
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise
        finally:
            self.proc.stdout.close()


def protocol(client):
    for malformed in (b"{", b"\xff", b" " * (LINE_BYTES + 1)):
        client.send(malformed)
        assert client.receive()["error"]["code"] == PARSE_ERROR
    client.request("ping")
    for invalid in (b"true", b"[]", b'{"jsonrpc":"2.0","id":true,"method":"ping"}'):
        client.send(invalid)
        assert client.receive()["error"]["code"] == INVALID_REQUEST
    client.request("tools/list", error=INVALID_REQUEST)
    client.request("server/discover", {"_meta": {}}, INVALID_PARAMS)
    unknown = {**MODERN_META, VERSION_KEY: "1990-01-01"}
    client.request("server/discover", {"_meta": unknown}, UNSUPPORTED)
    discovered = client.request("server/discover", {"_meta": MODERN_META})
    assert discovered["resultType"] == "complete" and MODERN in discovered["supportedVersions"]
    modern_tools = client.request("tools/list", {"_meta": MODERN_META})
    assert {tool["name"] for tool in modern_tools["tools"]} == TOOLS
    for result in (discovered, modern_tools):
        assert type(result["ttlMs"]) is int and result["ttlMs"] == CATALOG_TTL_MS
        assert result["cacheScope"] == CATALOG_SCOPE
    assert not client.invoke("list_libraries", modern=True)["items"]
    initialize(client)
    client.request("tools/call", {"name": "write_file"}, INVALID_PARAMS)
    client.request("tools/call", {"name": "get_topic", "arguments": []}, INVALID_PARAMS)
    client.request("tools/list", [], INVALID_PARAMS)
    client.request("tools/list", {"cursor": "unknown"}, INVALID_PARAMS)
    for query in (None, True, 1, {}, [], " ", "a\x00b", "字" * (MAX_QUERY + 1)):
        client.invoke("search_knowledge", {"query": query}, denied=True)
    for bad in ({"offset": -1}, {"limit": 0}, {"limit": True}, {"offset": 1.5}, {"limit": "1"},
                {"limit": 1.0}, {"offset": 2 ** 64},
                {"path": "/tmp"}, {"library_id": "../x"}, {"folder_id": uid()}, {"revision": uid()}):
        client.invoke("search_knowledge", {"query": "x", **bad}, denied=True)


def initialize(client, name="PaperIsleUI"):
    init = client.request("initialize", {"protocolVersion": LEGACY, "capabilities": {},
                                         "clientInfo": {"name": name, "version": "test"}})
    assert init["protocolVersion"] == LEGACY and "tools" in init["capabilities"]
    assert init["serverInfo"]["version"] == HELPER_VERSION
    client.request("tools/list", error=INVALID_REQUEST)
    client.send(json.dumps({"jsonrpc": RPC, "method": "notifications/initialized"}).encode())
    listed = client.request("tools/list")["tools"]
    assert {tool["name"] for tool in listed} == TOOLS
    for tool in listed:
        assert tool["annotations"]["readOnlyHint"] and not tool["annotations"]["destructiveHint"]
        assert tool["inputSchema"]["additionalProperties"] is False
        if tool["name"] in {"list_topics", "search_knowledge"}:
            assert FILTERS.issubset(tool["inputSchema"]["properties"])
        if tool["name"] == "search_knowledge":
            schema = tool["inputSchema"]
            assert not schema["required"]
            assert {option["required"][0] for option in schema["anyOf"]} == FILTERS | {"query"}
        if tool["name"] == IMAGE_TOOL:
            schema = tool["inputSchema"]
            assert set(schema["required"]) == {"library_id", "topic_id", "source_id"}
            assert set(schema["properties"]) == set(schema["required"]) | {"revision"}


def blank_pdf():
    """Build a valid single-page PDF with no text layer, without external fixtures."""
    data = bytearray(b"%PDF-1.4\n")
    offsets = []
    for item in (b"/Type /Catalog /Pages 2 0 R", b"/Type /Pages /Kids [3 0 R] /Count 1",
                 b"/Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources <<>> /Contents []"):
        offsets.append(len(data))
        data.extend(f"{len(offsets)} 0 obj\n<< ".encode() + item + b" >>\nendobj\n")
    xref = len(data)
    count = len(offsets) + 1
    data.extend(f"xref\n0 {count}\n0000000000 65535 f \n".encode())
    for offset in offsets:
        data.extend(f"{offset:010} 00000 n \n".encode())
    data.extend(f"trailer\n<< /Size {count} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
    return bytes(data)


def second_fixture(root, shared_id):
    """Reuse the demo's topic ID in another library. Its content must remain isolated."""
    (root / "Sources").mkdir(parents=True)
    (root / "Wiki").mkdir()
    parent = {"id": uid(), "name": "归档"}
    child = {"id": uid(), "name": "子目录", "parentID": parent["id"]}
    pdf = blank_pdf()
    digest = hashlib.sha256(pdf).hexdigest()
    (root / "Sources" / f"{digest}.pdf").write_bytes(pdf)
    (root / "Sources" / f"{IMAGE_DIGEST}.png").write_bytes(SAMPLE_PNG)
    title, version = "扫描档案", uid()
    md = (f"# {title}\n\n{PRIVATE_BODY}\n\n### 来源 1 · [{SCAN_NAME}](../Sources/{digest}.pdf)\n\n"
          f"\n### 来源 2 · [{IMAGE_NAME}](../Sources/{IMAGE_DIGEST}.png)\n\n").encode()
    (root / "Wiki" / f"{title}-{version}.md").write_bytes(md)
    doc = dict(id=shared_id, title=title, version=version, bodyBytes=len(PRIVATE_BODY.encode()),
               folderID=child["id"], digest=hashlib.sha256(md).hexdigest(), modified=0,
               sources=[dict(id=uid(), name=SCAN_NAME, digest=digest, imageOnlyPDF=True),
                        dict(id=uid(), name=IMAGE_NAME, digest=IMAGE_DIGEST)])
    manifest = dict(schema=SCAN_SCHEMA, id=uid(), revision=uid(), name="扫描资料",
                    documents=[doc], folders=[parent, child, {"id": uid(), "name": "空目录"}])
    (root / MANIFEST).write_text(json.dumps(manifest), encoding="utf-8")
    return manifest


def filter_checks(client, library, documents):
    """Derive expected results from the fixture, including a round-trip of the actual UTC boundary."""
    tags = next(doc["tags"] for doc in documents if len(doc.get("tags", [])) > 1)
    selected = {doc["id"] for doc in documents if set(tags).issubset(doc.get("tags", []))}
    args = {**library, "tags": tags}
    rows = client.invoke("search_knowledge", args, modern=True)["items"]
    assert {item["topic_id"] for item in rows} == selected
    assert all("excerpt" not in item and "matched_field" not in item for item in rows)
    start = min(item["modified_at"] for item in rows)
    assert start.endswith("Z")
    assert client.invoke("list_topics", {**args, "modified_from": start})["total"] == len(selected)
    assert client.invoke("search_knowledge", {**args, "modified_before": start})["total"] == 0
    client.invoke("list_topics", {**args, "modified_from": start, "modified_before": start}, denied=True)
    client.invoke("search_knowledge", {**library, "tags": tags + tags}, denied=True)
    for tool in sorted(NOTE_TOOLS):
        client.invoke(tool, denied=True)


def demo_checks(client, manifest):
    library = {"library_id": manifest["id"]}
    # The session may acknowledge ping before its concurrent tools/call finishes.
    client.send(json.dumps({"jsonrpc": RPC, "method": "tools/call", "id": "probe",
                            "params": {"name": "list_topics", "arguments": library}}).encode())
    client.send(json.dumps({"jsonrpc": RPC, "method": "ping", "id": "alive"}).encode())
    replies = {item["id"]: item["result"] for item in (client.receive(), client.receive())}
    assert replies["alive"] == {} and not replies["probe"]["isError"]
    listed = client.invoke("list_libraries")["items"]
    assert len(listed) == 1 and listed[0]["library_id"] == manifest["id"]
    assert listed[0]["count"] == len(manifest["documents"])
    assert listed[0]["folder_count"] == len(manifest["folders"])
    page = client.invoke("list_topics", {**library, "limit": 1})
    assert len(page["items"]) == 1 and page["next_offset"] == 1
    next_page = client.invoke("list_topics", {**library, "offset": page["next_offset"]})
    all_ids = {d["topic_id"] for d in page["items"] + next_page["items"]}
    assert all_ids == {d["id"] for d in manifest["documents"]}
    filter_checks(client, library, manifest["documents"])
    results = client.invoke("search_knowledge", {"query": TOPIC_TERM})
    assert results["total"] == 1
    hit = results["items"][0]
    assert hit["link"] == f"paperisle://document/{manifest['id']}/{hit['topic_id']}"
    topic = {**library, "topic_id": hit["topic_id"], "revision": hit["revision"]}
    first = client.invoke("get_topic", {**topic, "length": 4})
    assert len(first["text"]) == first["next_offset"] == 4
    rest = client.invoke("get_topic", {**topic, "offset": first["next_offset"]})
    assert first["text"] + rest["text"] == client.invoke("get_topic", topic)["text"]
    source_hit = client.invoke("search_knowledge", {"query": SOURCE_TERM})["items"][0]
    original = {**topic, "source_id": source_hit["source_id"], "segment": source_hit["segment"]}
    source = client.invoke("get_source", original)
    assert SOURCE_TERM in source["text"] and source["locator"] == source_hit["locator"]
    for segment in (0, True, source["segments"] + 1):
        client.invoke("get_source", {**original, "segment": segment}, denied=True)
    unrelated = next(d for d in all_ids if d != topic["topic_id"])
    client.invoke("get_source", {**original, "topic_id": unrelated}, denied=True)
    for bad in ({"library_id": uid()}, {"revision": uid()}, {"offset": -1}, {"path": MANIFEST}):
        client.invoke("get_topic", {**topic, **bad}, denied=True)
    for field in ("body", "attribute", "filename"):
        query = DEMO_CHECKS[field]
        matches = client.invoke("search_knowledge", {"query": query})
        assert any(item["matched_field"] == field for item in matches["items"])
    assert client.invoke("search_knowledge", {"query": uid()})["total"] == 0
    return topic, original


def nested_checks(client, manifest):
    library = {"library_id": manifest["id"], "revision": manifest["revision"]}
    parent, child, empty = manifest["folders"]
    folders = client.invoke("list_folders", {**library, "limit": 1})
    assert folders["total"] == 2 and folders["next_offset"] == 1
    rest = client.invoke("list_folders", {**library, "offset": folders["next_offset"]})
    assert {f["folder_id"] for f in folders["items"] + rest["items"]} == {parent["id"], empty["id"]}
    children = client.invoke("list_folders", {**library, "parent_id": parent["id"]})
    assert children["total"] == 1 and children["items"][0]["folder_id"] == child["id"]
    client.invoke("list_folders", {**library, "parent_id": uid()}, denied=True)
    client.invoke("list_topics", {**library, "folder_id": uid()}, denied=True)
    scope = {**library, "folder_id": parent["id"]}
    listing = client.invoke("list_topics", scope)
    assert listing["total"] == 1 and listing["items"][0]["folder_id"] == child["id"]
    assert listing["items"][0]["image_count"] == 1
    assert client.invoke("list_topics", {**library, "folder_id": empty["id"]})["total"] == 0
    search = client.invoke("search_knowledge", {**scope, "query": PRIVATE_TERM})
    hit = search["items"][0]
    assert hit["image_count"] == 1
    assert hit["folder_path"] == [parent["name"], child["name"]]
    topic = {**library, "topic_id": hit["topic_id"]}
    first = client.invoke("get_topic", {**topic, "length": 3})
    second = client.invoke("get_topic", {**topic, "offset": first["next_offset"]})
    assert first["text"] == PRIVATE_BODY[:3] and second["text"] == PRIVATE_BODY[3:]
    scan = first["sources"][0]
    assert scan["name"] == SCAN_NAME and scan["segments"] == 0
    client.invoke("get_source", {**topic, "source_id": scan["source_id"], "segment": 1}, denied=True)


def image_checks(client, grant, entry, alternate, scans):
    """The same helper must observe changes in image access without restarting."""
    parent, child, empty = scans["folders"]
    topic = {"library_id": scans["id"], "topic_id": scans["documents"][0]["id"]}
    original = client.invoke("get_topic", topic)
    image = image_request(original, enabled=False)
    client.invoke(IMAGE_TOOL, image, denied=True)

    allowed = {**alternate, IMAGE_ACCESS: True}
    grant([allowed, {**entry, IMAGE_ACCESS: True}])
    enabled = client.invoke("get_topic", topic)
    assert enabled["text"] == original["text"] == PRIVATE_BODY
    assert image_request(enabled, enabled=True) == image
    client.invoke(IMAGE_TOOL, image)
    client.invoke("get_source", {**image, "segment": 1}, denied=True)
    for invalid in ({"topic_id": uid()}, {"source_id": original["sources"][0]["source_id"]},
                    {"source_id": uid()}, {"source_id": "../Sources/" + IMAGE_NAME}, {"revision": uid()},
                    {"path": MANIFEST}, {"segment": 1}):
        client.invoke(IMAGE_TOOL, {**image, **invalid}, denied=True)
    client.invoke(IMAGE_TOOL, topic, denied=True)
    without_revision = {key: value for key, value in image.items() if key != "revision"}
    client.invoke(IMAGE_TOOL, {**without_revision, "library_id": entry["id"]}, denied=True)

    # A grant to the parent must include the child. A narrower grant must deny old IDs.
    grant([{**allowed, FOLDER_IDS: [parent["id"]]}])
    client.invoke(IMAGE_TOOL, image, modern=True)
    grant([{**allowed, FOLDER_IDS: [empty["id"]]}])
    assert client.invoke(IMAGE_TOOL, image, denied=True) == client.invoke(
        IMAGE_TOOL, {**image, "topic_id": uid()}, denied=True)
    grant([{**allowed, FOLDER_IDS: [child["id"]]}])
    assert client.invoke(IMAGE_TOOL, without_revision)["revision"] == image["revision"]
    grant([{**alternate, FOLDER_IDS: [child["id"]]}])
    assert image_request(client.invoke("get_topic", topic), enabled=False) == image
    client.invoke(IMAGE_TOOL, image, denied=True)
    grant([])
    client.invoke(IMAGE_TOOL, image, denied=True)
    for invalid in (None, 1, "true"):
        grant([{**alternate, IMAGE_ACCESS: invalid}])
        client.invoke("list_libraries", denied=True)


def folder_checks(client, grant, entry, manifest, topic, original, alternate, scans):
    """Narrow both grants in the open session. The two libraries share a topic UUID."""
    def hidden(name, args, field):
        actual = client.invoke(name, args, denied=True)
        absent = client.invoke(name, {**args, field: uid()}, denied=True)
        assert actual == absent, "Hidden ID should be indistinguishable from an unknown ID"

    parent, child, empty = scans["folders"]
    scoped = {"library_id": scans["id"]}
    scan = {**scoped, "topic_id": topic["topic_id"]}
    root = next(d["folderID"] for d in manifest["documents"] if d["id"] == topic["topic_id"])
    shown = {d["id"] for d in manifest["documents"] if d.get("folderID") == root}
    manual = {**entry, FOLDER_IDS: [root]}
    grant([manual, {**alternate, FOLDER_IDS: [child["id"]]}])
    books = {b["library_id"]: b for b in client.invoke("list_libraries")["items"]}
    assert books[entry["id"]]["count"] == len(shown) and books[entry["id"]]["folder_count"] == 1
    assert books[scans["id"]]["count"] == books[scans["id"]]["folder_count"] == 1
    folders = client.invoke("list_folders", scoped)
    top, = folders["items"]
    assert top["parent_id"] is None and top["folder_id"] == child["id"] and top["topic_count"] == 1
    assert parent["name"] not in json.dumps(folders, ensure_ascii=False)
    hidden("list_folders", {**scoped, "parent_id": parent["id"]}, "parent_id")
    hidden("list_topics", {**scoped, "folder_id": empty["id"]}, "folder_id")
    hidden("search_knowledge", {**scoped, "folder_id": parent["id"], "query": PRIVATE_TERM}, "folder_id")
    assert client.invoke("search_knowledge", {"query": PRIVATE_TERM})["items"][0]["folder_path"] == [child["name"]]
    assert client.invoke("get_topic", scan, modern=True)["folder_path"] == [child["name"]]
    assert SOURCE_TERM in client.invoke("get_source", original)["text"]
    page = client.invoke("list_topics", {"limit": 1})
    assert page["total"] == len(shown) + 1 and page["next_offset"] == 1
    rest = client.invoke("list_topics", {"offset": page["next_offset"]})
    assert {(d["library_id"], d["topic_id"]) for d in page["items"] + rest["items"]} == (
        {(entry["id"], item) for item in shown} | {(scans["id"], topic["topic_id"])})

    # Keep the same paths and library IDs. Previously returned IDs and revision must not bypass a narrower scope.
    other = next(f["id"] for f in manifest["folders"] if f["id"] != root)
    grant([{**entry, FOLDER_IDS: [other]}, {**alternate, FOLDER_IDS: [empty["id"]]}])
    hidden("get_topic", topic, "topic_id")
    hidden("get_source", original, "topic_id")
    hidden("get_topic", scan, "topic_id")
    hidden("get_source", {**scan, "source_id": scans["documents"][0]["sources"][0]["id"], "segment": 1}, "topic_id")
    for query in (PRIVATE_TERM, SOURCE_TERM):
        assert client.invoke("search_knowledge", {"query": query})["total"] == 0
    assert client.invoke("list_topics", scoped)["total"] == 0
    client.invoke("list_topics", {**scoped, "offset": 1}, denied=True)
    for invalid in (None, [], child["id"], ["bad"], [child["id"], child["id"]]):
        grant([{**alternate, FOLDER_IDS: invalid}])
        client.invoke("list_libraries", denied=True)


def movement_checks(client, grant, entry, scans, path):
    """Only the harness edits the synthetic fixture after its original fingerprint has been verified."""
    def commit():
        scans["revision"] = uid()
        path.write_text(json.dumps(scans), encoding="utf-8")

    parent, child, empty = scans["folders"]
    library = {"library_id": scans["id"]}
    topic = {**library, "topic_id": scans["documents"][0]["id"]}
    grant([{**entry, FOLDER_IDS: [empty["id"]]}])
    child["parentID"] = empty["id"]
    commit()
    assert client.invoke("get_topic", topic)["folder_path"] == [empty["name"], child["name"]]
    child["parentID"] = parent["id"]
    empty["name"] = child["name"]
    commit()
    client.invoke("get_topic", topic, denied=True)
    assert client.invoke("list_libraries")["items"][0]["count"] == 0
    grant([{**entry, FOLDER_IDS: [child["id"], empty["id"]]}])
    roots = client.invoke("list_folders", library)["items"]
    assert {f["folder_id"] for f in roots} == {child["id"], empty["id"]}
    assert all(f["parent_id"] is None and f["name"] == child["name"] for f in roots)
    empty["id"] = uid()
    commit()
    unavailable = client.invoke("list_libraries")
    assert unavailable["unavailable_libraries"] == 1 and not unavailable["items"]
    client.invoke("get_topic", topic, denied=True)


def audit_checks(home, identity, other, private_values):
    path = home / AUDIT_FILE
    assert stat.S_IMODE(path.stat().st_mode) == PRIVATE_MODE
    events = json.loads(path.read_bytes())
    assert isinstance(events, list) and 0 < len(events) <= AUDIT_MAX_EVENTS
    assert all(set(item) in (AUDIT_FIELDS, AUDIT_FIELDS | {"clientID"}) for item in events)
    assert all(item["tool"] in TOOLS for item in events)
    assert {item.get("clientID") for item in events if item["outcome"] == "allowed"} == {identity.id, other.id}
    assert any(item["outcome"] == "denied" and item.get("clientID") is None for item in events)
    raw = json.dumps(events, ensure_ascii=False)
    assert all(value not in raw for value in private_values), "unexpected sensitive field in audit"
    assert all(item.token not in raw and item.name not in raw for item in (identity, other))


def isolation_checks(client, identity, entry, alternate, topic, original, scans):
    """Untrusted clientInfo and protocol negotiation cannot select a different grant."""
    server, home = client.server, client.home
    first = identity.record([entry])
    other = TestIdentity("另一个测试端")
    second = other.record([{**alternate, IMAGE_ACCESS: True}])
    scan = {"library_id": alternate["id"], "topic_id": topic["topic_id"]}
    image = {**scan, "source_id": scans["documents"][0]["sources"][1]["id"]}
    library = {"library_id": entry["id"]}
    calls = {
        "list_libraries": {}, "list_topics": library, "list_folders": library,
        "get_topic": topic, "search_knowledge": {"query": SOURCE_TERM},
        "get_source": original, IMAGE_TOOL: image,
    }
    assert set(calls) == TOOLS
    frames = 0
    authorize(home, first, second)
    # No inheritance of the harness environment, no fallback to the first record.
    for invalid in (None, "", identity.token[:-1], identity.token + "0",
                    "G" + identity.token[1:], secrets.token_hex(TOKEN_BYTES)):
        untrusted = Client(server, home, invalid)
        try:
            untrusted.request("ping")
            untrusted.request("server/discover", {"_meta": MODERN_META})
            assert {t["name"] for t in untrusted.request("tools/list", {"_meta": MODERN_META})["tools"]} == TOOLS
            for modern in (True, False):
                if not modern:
                    initialize(untrusted, identity.name)
                for name, arguments in calls.items():
                    result = untrusted.invoke(name, arguments, denied=True, modern=modern)
                    assert all(value not in result for value in (entry["id"], alternate["id"], topic["topic_id"]))
        finally:
            untrusted.close()
        frames += untrusted.frames

    # A reported name matching the first profile must leave the second profile isolated.
    peer = Client(server, home, other.token)
    try:
        assert peer.invoke("get_topic", scan, modern=True)["text"] == PRIVATE_BODY
        initialize(peer, identity.name)
        assert [r["library_id"] for r in client.invoke("list_libraries")["items"]] == [entry["id"]]
        assert [r["library_id"] for r in peer.invoke("list_libraries")["items"]] == [alternate["id"]]
        peer.invoke("get_topic", topic, denied=True)
        peer.invoke("get_source", original, modern=True, denied=True)
        client.invoke("get_topic", scan, denied=True)
        client.invoke(IMAGE_TOOL, image, modern=True, denied=True)
        # Same library and document, but different image privileges.
        authorize(home, identity.record([entry, alternate]), second)
        assert client.invoke("get_topic", scan)["text"] == PRIVATE_BODY
        client.invoke(IMAGE_TOOL, image, denied=True)
        peer.invoke(IMAGE_TOOL, image)
        authorize(home, identity.record([entry]))
        peer.invoke(IMAGE_TOOL, image, denied=True)
        peer.invoke("list_libraries", modern=True, denied=True)
        assert client.invoke("get_topic", topic)["text"]
    finally:
        peer.close()
    frames += peer.frames
    audit_checks(home, identity, other, (entry["path"], alternate["path"], entry["id"], topic["topic_id"],
                                        PRIVATE_TERM, SOURCE_TERM, first["digest"], second["digest"]))
    # A writable or unreadable audit file must not quietly disable auditing.
    audit = home / AUDIT_FILE
    audit.chmod(PRIVATE_MODE | stat.S_IRGRP)
    try:
        client.invoke("get_topic", topic, denied=True)
    finally:
        audit.chmod(PRIVATE_MODE)
    assert client.invoke("get_topic", topic)["text"]
    # Truncating a v2 grant must not silently restore whole-library access.
    for damaged in (entry, dict(entry, scope="folders"), dict(entry, scope="unknown")):
        authorize(home, dict(first, grants=[damaged]))
        client.invoke("get_topic", topic, denied=True)
    # Old shared records and unconfirmed migration candidates do not grant anything.
    replace_registry(home, [entry])
    client.invoke("list_libraries", modern=True, denied=True)
    client.invoke("get_topic", topic, denied=True)
    authorize(home, identity.record([]), pending=[entry])
    assert client.invoke("list_libraries")["items"] == []
    client.invoke("get_topic", topic, denied=True)
    return frames


def verify(client, fixture, home, identity):
    registry = home / AUTH_FILE

    def grant(entries):
        authorize(home, identity.record(entries))

    manifest_path = fixture / MANIFEST
    manifest = json.loads(manifest_path.read_bytes())
    first_id = next(d["id"] for d in manifest["documents"] if TOPIC_TERM in d["title"])
    second = home / "同 ID 扫描库"
    scans = second_fixture(second, first_id)
    before = {root: fingerprint(root) for root in (fixture, second)}
    entry = {"id": manifest["id"], "path": str(fixture)}
    alternate = {"id": scans["id"], "path": str(second)}
    grant([])
    protocol(client)
    assert client.invoke("list_libraries")["items"] == []
    client.invoke("list_topics", {"library_id": manifest["id"]}, denied=True)
    grant([entry])
    topic, original = demo_checks(client, manifest)
    other_topic = {"library_id": scans["id"], "topic_id": first_id}
    client.invoke("get_topic", other_topic, denied=True)
    assert client.invoke("search_knowledge", {"query": PRIVATE_TERM})["total"] == 0
    additional_frames = isolation_checks(client, identity, entry, alternate, topic, original, scans)
    grant([entry, alternate])
    nested_checks(client, scans)
    assert client.invoke("list_libraries")["total"] == 2
    results = client.invoke("list_topics")["items"]
    assert {item["library_id"] for item in results if item["topic_id"] == first_id} == {entry["id"], alternate["id"]}
    image_checks(client, grant, entry, alternate, scans)
    folder_checks(client, grant, entry, manifest, topic, original, alternate, scans)
    grant([alternate])
    client.invoke("get_topic", {"library_id": entry["id"], "topic_id": first_id}, denied=True)
    assert client.invoke("get_topic", other_topic, modern=True)["text"] == PRIVATE_BODY
    grant([])
    assert client.invoke("list_topics")["items"] == []
    client.invoke("get_source", original, denied=True)
    client.invoke("get_topic", topic, denied=True)
    client.invoke("get_topic", other_topic, denied=True)
    registry.unlink()
    for root, expected in before.items():
        assert fingerprint(root) == expected, "MCP changed library contents or file metadata"
    movement_checks(client, grant, alternate, scans, second / MANIFEST)
    grant([entry])
    registry.chmod(PRIVATE_MODE | stat.S_IRGRP)
    client.invoke("list_libraries", denied=True)
    registry.chmod(PRIVATE_MODE)
    saved = registry.with_suffix(".saved")
    registry.rename(saved)
    registry.symlink_to(saved)
    client.invoke("list_libraries", denied=True)
    registry.unlink()
    saved.rename(registry)
    manifest["revision"] = uid()
    manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
    client.invoke("get_topic", topic, denied=True)
    refreshed = client.invoke("get_topic", {**topic, "revision": manifest["revision"]})
    assert refreshed["revision"] == manifest["revision"]
    manifest["id"] = uid()
    manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
    assert client.invoke("list_libraries")["unavailable_libraries"] == 1
    client.invoke("get_topic", topic, denied=True)
    grant([entry, entry])
    client.invoke("list_libraries", denied=True)
    return client.frames + additional_frames


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("example_library", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Run tests without Python optimization so assertions remain enabled")
    with tempfile.TemporaryDirectory(prefix="isle-mcp-") as location:
        home = Path(location).absolute()
        # Match Foundation's standardizedFileURL, which removes Darwin's /private alias.
        if home.parts[:2] == ("/", "private"):
            alias = Path("/", *home.parts[2:])
            if alias.exists() and alias.samefile(home):
                home = alias
        fixture = home / "示例"
        shutil.copytree(args.example_library, fixture, symlinks=True)
        fingerprint(fixture)
        manifest = fixture / MANIFEST
        if not manifest.is_file():
            raise ValueError("Expected a local example library with a regular manifest")
        manifest.chmod(PRIVATE_MODE)
        identity = TestIdentity()
        client = Client(args.server.resolve(strict=True), home, identity.token)
        try:
            frames = verify(client, fixture, home, identity)
        finally:
            client.close()
        print(f"MCP stdio OK · {frames} input frames · {len(TOOLS)} tools, protocol, schema {SCAN_SCHEMA}, "
              "client isolation, token rejection, legacy isolation, tag and time filters, note isolation, "
              "image preview, folder grants, scope changes, nested scopes, paging, citations, path privacy, ID isolation, revocation, revision, "
              "identity and unchanged libraries")


if __name__ == "__main__":
    main()
