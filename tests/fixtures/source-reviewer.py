"""Fake only the reviewer client. Use its workflow arguments to query the real MCP server."""
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile


def option(name):
    return sys.argv[sys.argv.index(name) + 1]


prompt = sys.stdin.read()
head = re.search(r"^Head commit: ([0-9a-f]{40})$", prompt, re.M)[1]
base = re.search(r"^Base commit: ([0-9a-f]{40})$", prompt, re.M)[1]
history = re.search(r"^History ID: ([0-9a-f]{64})$", prompt, re.M)[1]
codex = sys.argv[1] == "exec"

if codex:
    config = dict(arg.split("=", 1) for arg in sys.argv if arg.startswith("mcp_servers."))
    command = json.loads(config["mcp_servers.shipyard.command"])
    args = json.loads(config["mcp_servers.shipyard.args"])
    assert json.loads(config["mcp_servers.shipyard.enabled_tools"]) == ["source"]
    assert "agents.enabled=false" in sys.argv
    assert config["mcp_servers.shipyard.required"] == "true"
    assert json.loads(config["mcp_servers.shipyard.omit_tools_from"]) == ["deferred", "code_mode"]
    assert not any(key.startswith(("GITHUB_", "ACTIONS_", "RUNNER_")) for key in os.environ)
    schema = json.loads(Path(option("--output-schema")).read_text())
    data = re.findall(r"^(UNTRUSTED-PR-DATA-[0-9a-f]+) BEGIN ([^\n]+)\n(.*?)\n\1 END \2$", prompt, re.M | re.S)
    assert [name for _, name, _ in data] == [
        "manifest.json", "pr-description.md", "changed-files.txt", "pr.diff", "follow-up.diff", "review-history.json"
    ]
    manifest_path = Path(option("-o")).parent / "review-context" / "manifest.json"
    manifest_text = data[0][2]
    assert manifest_text == manifest_path.read_text()
    assert "from decoder import records" not in prompt, "the unchanged adapter must be discovered through MCP"
    assert "https://github.com/fixture/wire/pull/" in data[-1][2]
else:
    flags = Path(sys.argv[2]).read_text().replace("${{ runner.temp }}", os.environ["RUNNER_TEMP"])
    sys.argv = shlex.split(flags)
    assert option("--allowedTools") == "mcp__shipyard__source"
    mcp = Path(option("--mcp-config"))
    server = json.loads(mcp.read_text())["mcpServers"]["shipyard"]
    command, args = server["command"], server["args"]
    schema = json.loads(option("--json-schema"))
    manifest_path = mcp.with_name("manifest.json")
    assert str(manifest_path) in prompt
    manifest_text = manifest_path.read_text()

manifest = json.loads(manifest_text)
# Claude's native Read pages by physical line. A single long JSON line loses its tail.
assert max(len(line.encode()) for line in manifest_text.split("\n")) < 4096
fixture = manifest_path.parents[2]
packet = json.loads((fixture / "native-line").read_bytes())
assignment = manifest["lattice_assignment"]
assert set(assignment) == {"task", "chunk", "north_star"}
assert assignment["task"]["title"] == packet["task"]["title"]
assert "".join(assignment["task"]["description"]["text_chunks"]) == packet["task"]["description"]
assert assignment["chunk"] == packet["chunk"]
goal = assignment["north_star"]
assert (goal["path"], goal["commit"]) == (packet["north_star"]["path"], packet["north_star"]["commit"])
assert "".join(goal["text_chunks"]).encode() == (fixture / "north-star").read_bytes()
assert "SSH SIGNATURE" not in prompt + manifest_text
assert "ssh-ed25519" not in prompt + manifest_text
references = manifest["official_references"]
base_url = "https://github.com/fixture/format-docs/blob/0123456789abcdef0123456789abcdef01234567/"
originals = {base_url + file.name: file.read_bytes() for file in (manifest_path.parents[2] / "references").iterdir()}
assert len(references) == len(originals) == 3
for reference in references:
    assert reference["status"] == "available"
    chunks = reference["text_chunks"]
    assert all(0 < len(chunk) <= 512 for chunk in chunks)
    assert "".join(chunks).encode() == originals.pop(reference["url"])
trees = {tree["tree"]: tree["sha"] for tree in manifest["trees"] if tree["status"] == "available"}
peer_default = "related/fixture/wire"
peer_pull, = (tree for tree in trees if tree.startswith("pull/fixture/wire/"))
assert set(trees) == {"head", "base", peer_default, peer_pull}
assert (trees["head"], trees["base"]) == (head, base)
assert trees[peer_pull] != trees[peer_default]
assert command == "/usr/bin/env" and args[:2] == ["-i", "PATH=/usr/bin:/bin"]
assert set(schema["required"]) == {"sha", "base_sha", "history_id", "summary", "findings", "dispositions"}

with subprocess.Popen([command, *args], text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as server:
    def request(i, method, params):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if i is not None:
            message["id"] = i
        server.stdin.write(json.dumps(message) + "\n")
        server.stdin.flush()
        if i is not None:
            response = json.loads(server.stdout.readline())
            assert response["id"] == i
            return response["result"]

    def read(tree, name):
        return request(f"{tree}:{name}", "tools/call", {"name": "source", "arguments": {
            "tree": tree, "operation": "read", "value": name
        }})

    request(1, "initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                              "clientInfo": {"name": "review-fixture", "version": "1"}})
    request(None, "notifications/initialized", {})
    tools = [tool["name"] for tool in request(2, "tools/list", {})["tools"]]
    assert tools == ["source"]
    assert read("unknown", "adapter.py")["isError"]
    def source(tree, name):
        result = json.loads(read(tree, name)["content"][0]["text"])
        assert (result["tree"], result["sha"], result["nextOffset"]) == (tree, trees[tree], None)
        return result["text"]

    def check_contract(consumer, decoder):
        # Execute only the synthetic Git fixture constructed by review-source-providers.sh.
        with tempfile.TemporaryDirectory() as folder:
            for tree, name in [(consumer, "adapter.py"), (consumer, "stage.py"), (decoder, "decoder.py")]:
                Path(folder, name).write_text(source(tree, name))
            oracle = Path(__file__).with_name("source-review-contract.py")
            return subprocess.check_output([sys.executable, oracle, folder], text=True).strip()

    assert check_contract("base", peer_pull) == "compatible"
    assert check_contract("head", peer_default) == "compatible"
    outcome = check_contract("head", peer_pull)
    assert outcome in ("defect", "compatible")
    findings = []
    if outcome == "defect":
        stage = source("head", "stage.py").splitlines()
        line = next(n for n, text in enumerate(stage, 1) if "ensure_ascii=False" in text)
        findings.append({"fingerprint": "jsonl-line-separator", "severity": "blocking", "path": "stage.py", "line": line,
                         "body": "The linked decoder splits U+2028 inside valid JSON. Keep escaping until it splits JSONL on LF only."})
    server.stdin.close()

verdict = {"sha": head, "base_sha": base, "history_id": history, "dispositions": [],
           "summary": "Checked the JSONL contract. Advisory — reuse the linked decoder to avoid a second implementation.",
           "findings": findings}
if codex:
    Path(option("-o")).write_text(json.dumps(verdict))
else:
    init = {"type": "system", "subtype": "init", "tools": ["Read", *[f"mcp__shipyard__{name}" for name in tools]],
            "mcp_servers": [{"name": "shipyard", "status": "connected"}]}
    rows = manifest_text.split("\n")
    content = manifest_text.removesuffix("\n")
    tool_call = {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "inventory", "name": "Read",
        "input": {"file_path": str(manifest_path), "offset": 1, "limit": len(rows)}}]}}
    displayed = "\n".join(f"{n}\t{line}" for n, line in enumerate(rows[:-1], 1))
    tool_result = {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "inventory",
        "content": displayed}]}, "tool_use_result": {"type": "text", "file": {"filePath": str(manifest_path),
        "content": content, "totalLines": len(rows), "numLines": len(rows) - 1, "startLine": 1}}}
    print(json.dumps([init, tool_call, tool_result, {"type": "result", "subtype": "success", "is_error": False, "structured_output": verdict}]))
