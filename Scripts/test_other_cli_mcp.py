"""Test local stdio registrations in throwaway client profiles, without model turns.

Pass the bundled helper and demo folder, then one or more of --claude PATH,
--gemini PATH, --opencode PATH, --copilot PATH. No downloads or installations.
Copilot's mcp list verifies registration only, not connectivity.
"""
import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from test_mcp import MANIFEST, PRIVATE_MODE, TIMEOUT, TOOLS, fingerprint

NAME = "paperisle"
HOME_KEY = "PAPERISLE_HOME"
SANDBOX = Path("/usr/bin/sandbox-exec")
PROFILE = ('(version 1)(allow default)(deny network-outbound)'
           '(deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.securityd.xpc"))')
ANSI = re.compile(r"\x1b\[[0-9;]*m")
CLAUDE, GEMINI, OPENCODE = "claude", "gemini", "opencode"
COPILOT = "copilot"
CLIENTS = (CLAUDE, GEMINI, OPENCODE, COPILOT)
TOOL_LIST = sorted(TOOLS)
COPILOT_CONFIG = Path("config/copilot")
VERSION = ("--version",)
HEALTH = ("mcp", "list")
ADD = ("mcp", "add")
STDIO = ("--transport", "stdio")
USER = ("--scope", "user")
OFFLINE = {
    "NO_COLOR": "1", "DISABLE_TELEMETRY": "1", "DISABLE_AUTOUPDATER": "1",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "CLAUDE_CODE_DISABLE_CLAUDE_AI_MCP_SERVERS": "1",
    "GEMINI_TELEMETRY_ENABLED": "false", "OPENCODE_DISABLE_AUTOUPDATE": "true",
    "OPENCODE_DISABLE_MODELS_FETCH": "true", "OPENCODE_DISABLE_DEFAULT_PLUGINS": "true",
    "OPENCODE_DISABLE_CLAUDE_CODE": "true",
}


def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")
    path.chmod(PRIVATE_MODE)


@dataclass(frozen=True)
class Client:
    key: str
    executable: Path
    root: Path

    @property
    def config(self):
        path = self.root / {
            CLAUDE: "home/.claude/.claude.json",
            GEMINI: "home/.gemini/settings.json",
            OPENCODE: "config/opencode/opencode.json",
            COPILOT: COPILOT_CONFIG / "mcp-config.json",
        }[self.key]
        if self.key == OPENCODE and path.with_suffix(".jsonc").is_file():
            return path.with_suffix(".jsonc")
        return path

    def prepare(self):
        # Trust only this newly-created, empty fixture, in this temporary profile.
        work = self.root / "work"
        for name in ("home", "work", "tmp", "config", "state", "cache", "data"):
            (self.root / name).mkdir(parents=True)
        if self.key == COPILOT:
            self.config.parent.mkdir()
        if self.key == CLAUDE:
            save(self.config, {"projects": {str(work): {"hasTrustDialogAccepted": True}}})
        if self.key == GEMINI:
            save(self.config.with_name("trustedFolders.json"), {str(work): "TRUST_FOLDER"})

    def run(self, args):
        base = self.root
        node = shutil.which("node")
        env = {
            **OFFLINE,
            "PATH": os.pathsep.join([str(Path(node).parent), os.defpath]) if node else os.defpath,
            "LANG": "en_US.UTF-8", "HOME": str(base / "home"), "TMPDIR": str(base / "tmp"),
            "XDG_CONFIG_HOME": str(base / "config"), "XDG_DATA_HOME": str(base / "data"),
            "XDG_STATE_HOME": str(base / "state"), "XDG_CACHE_HOME": str(base / "cache"),
            "CLAUDE_CONFIG_DIR": str(base / "home/.claude"), "GEMINI_CLI_HOME": str(base / "home"),
            "COPILOT_HOME": str(base / COPILOT_CONFIG),
            HOME_KEY: str(base / "empty-default"),
        }
        command = [SANDBOX, "-p", PROFILE, self.executable, *args]
        result = subprocess.run(command, env=env, cwd=base / "work", stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, timeout=TIMEOUT)
        if result.returncode:
            raise RuntimeError(f"{self.key} exited {result.returncode} during {args[0]}")
        return ANSI.sub("", result.stdout + result.stderr).strip()

    def verify(self, helper, desktop):
        self.prepare()
        version = self.run(VERSION).splitlines()[0]
        env = ("--env", f"{HOME_KEY}={desktop}")
        if self.key == OPENCODE:
            args = (*ADD, NAME, *env, "--", helper)
            expected = {"type": "local", "command": [str(helper)], "environment": {HOME_KEY: str(desktop)}}
            field = "mcp"
        elif self.key == COPILOT:
            args = (*ADD, NAME, *env, "--tools", ",".join(TOOL_LIST), "--", helper)
            expected = {"type": "local", "command": str(helper), "args": [],
                        "tools": TOOL_LIST, "env": {HOME_KEY: str(desktop)}}
            field = "mcpServers"
        else:
            # Claude's --env is variadic. Another option ends its values before the server name.
            separator = ("--",) if self.key == CLAUDE else ()
            args = (*ADD, *USER, *env, *STDIO, NAME, *separator, helper)
            expected = {"command": str(helper), "args": [], "env": {HOME_KEY: str(desktop)}}
            field = "mcpServers"
        result = self.run(args)
        if not self.config.is_file():
            raise RuntimeError(result)
        registered = json.loads(self.config.read_text(encoding="utf-8"))[field][NAME]
        for key, value in expected.items():
            assert registered.get(key) == value, f"{self.key} changed {key}"
        if self.key == COPILOT:
            assert f"{NAME} (local)" in self.run(HEALTH)
            print(f"{version} · registered with {len(TOOL_LIST)} explicit tools (status not reported)", flush=True)
            return
        if self.key != OPENCODE:
            assert registered.get("type", "stdio") == "stdio"
        self.health("command", version)
        if self.key == OPENCODE:
            save(self.config, {field: {NAME: expected}})
            self.health("JSON", version)

    def health(self, source, version):
        output = self.run(HEALTH)
        assert any(NAME in line and re.search(r"\bconnected\b", line, re.I)
                   and "not connected" not in line.lower() for line in output.splitlines()), output
        print(f"{self.key} {version} · {source} · registered and connected", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("example_library", type=Path)
    for key in CLIENTS:
        parser.add_argument("--" + key, type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Enable assertions when running CLI integration tests")
    enabled = {key: getattr(args, key) for key in CLIENTS if getattr(args, key)}
    if not enabled or not SANDBOX.is_file():
        parser.error("at least one local client and the macOS sandbox runner are required")
    helper = args.server.resolve(strict=True)
    if not helper.is_file() or not os.access(helper, os.X_OK):
        parser.error("the server must be an executable file")
    if not (args.example_library / MANIFEST).is_file():
        parser.error("expected the bundled example library")
    for key, path in enabled.items():
        if not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f"expected an executable for {key}")
    with tempfile.TemporaryDirectory(prefix="paperisle-cli-") as tmp:
        root = Path(tmp).resolve()
        desktop = root / "纸屿 测试"
        library = desktop / "手册"
        shutil.copytree(args.example_library, library, symlinks=True)
        before = fingerprint(library)
        # Registration and discovery operate on public templates. Never install
        # a credential or give these throwaway profiles access to data.
        for key, path in enabled.items():
            Client(key, path.resolve(strict=True), root / key).verify(helper, desktop)
            assert fingerprint(library) == before, f"{key} modified the test library"


if __name__ == "__main__":
    main()
