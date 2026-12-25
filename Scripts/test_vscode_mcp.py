"""Register with the real VS Code CLI in a blank profile, then replay that entry over stdio.

This exercises editor-managed servers in User/mcp.json. It never starts an editor
window, Copilot, an agent host or a model. The stdio caller is the test client.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from test_mcp import Client, MANIFEST, PRIVATE_MODE, TIMEOUT, TestIdentity, fingerprint, verify


SERVER = "paperisle"
TRANSPORT = "stdio"
HOME_KEY = "PAPERISLE_HOME"
ADD = "--add-mcp"
PROFILE = Path("User") / "mcp.json"
SCRATCH = Path(__file__).resolve().parents[1] / ".build/mcp101/vscode"
CONFIG_LIMIT = 64 * 1024


def definition(helper, isolated, configuration):
    """Only accept the expected helper and fields. Never execute arbitrary user JSON."""
    entry = {"type": TRANSPORT, "command": str(helper), "args": []}
    if configuration is not None:
        if not configuration.is_file() or not 0 < configuration.stat().st_size <= CONFIG_LIMIT:
            raise ValueError("Expected a small standalone VS Code editor configuration")
        payload = json.loads(configuration.read_bytes())
        if not isinstance(payload, dict) or not isinstance(payload.get("servers"), dict):
            raise ValueError("Expected a servers object for editor-managed MCP")
        candidate = payload["servers"].get(SERVER)
        if not isinstance(candidate, dict):
            raise ValueError("Missing PaperIsle definition")
        entry = candidate.copy()
        env = entry.pop("env", {})
        if not isinstance(env, dict) or set(env) - {HOME_KEY}:
            raise ValueError("Unexpected environment fields")
        if HOME_KEY in env and (not isinstance(env[HOME_KEY], str) or not Path(env[HOME_KEY]).is_absolute()):
            raise ValueError("Expected an absolute application data directory")
        if (set(entry) - {"type", "command", "args"} or entry.get("type") != TRANSPORT
                or entry.get("command") != str(helper) or entry.get("args", []) != []):
            raise ValueError("Unexpected helper, transport or arguments")
    entry["env"] = {HOME_KEY: str(isolated)}
    return entry


def run(code, helper, demo, configuration):
    SCRATCH.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="registration-", dir=SCRATCH) as temp:
        root = Path(temp).resolve()
        home, data, plugins, tmp, isolated = [root / name for name in
                                              ("home", "data", "extensions", "tmp", "纸屿 例库")]
        for directory in (home, data, plugins, tmp, isolated):
            directory.mkdir()
        # Exclude IPC hooks, remote sessions and portable-profile overrides from the parent.
        env = {"PATH": os.defpath, "LANG": "en_US.UTF-8", "HOME": str(home),
               "TMPDIR": str(tmp), "VSCODE_CLI_DATA_DIR": str(home / "cli")}

        def cli(*arguments):
            command = [code, "--user-data-dir", data, "--extensions-dir", plugins, *arguments]
            return subprocess.run(command, env=env, cwd=root, timeout=TIMEOUT, text=True, check=True,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE).stdout

        help_text = cli("--help")
        if any(option not in help_text for option in (ADD, "--user-data-dir", "--extensions-dir")):
            raise RuntimeError("VS Code CLI lacks isolated MCP registration support")
        entry = definition(helper, isolated, configuration)
        cli(ADD, json.dumps({"name": SERVER, **entry}, ensure_ascii=False))
        profile = data / PROFILE
        if profile.is_symlink() or not profile.is_file() or not 0 < profile.stat().st_size <= CONFIG_LIMIT:
            raise ValueError("Missing or invalid profile")
        saved = json.loads(profile.read_bytes())["servers"][SERVER]
        if saved != entry:
            raise ValueError("VS Code stored an unexpected MCP definition")
        print("VS Code", cli("--version").splitlines()[0], "isolated --add-mcp and profile readback OK")

        # The VS Code CLI has no headless tools/call. Replay its verified result separately.
        app_home = Path(saved["env"][HOME_KEY])
        fixture = app_home / demo.name
        shutil.copytree(demo, fixture, symlinks=True)
        fingerprint(fixture)
        (fixture / MANIFEST).chmod(PRIVATE_MODE)
        # The editor registration is a public template. Only the independent
        # replay process below receives a disposable credential.
        identity = TestIdentity()
        client = Client(saved["command"], app_home, identity.token)
        try:
            frames = verify(client, fixture, app_home, identity)
        finally:
            client.close()
        print("Independent stdio replay with disposable credentials OK ·", frames, "frames")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("example_library", type=Path)
    parser.add_argument("--code", default=shutil.which("code"))
    parser.add_argument("--configuration", type=Path, help="Optional PaperIsle VS Code editor JSON")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Run without Python optimization so protocol assertions remain enabled")
    if not args.code:
        parser.error("VS Code CLI required")
    run(Path(args.code).resolve(strict=True), args.server.resolve(strict=True),
        args.example_library.resolve(strict=True), args.configuration)
