"""Fake Codex's process using the workflow's real prompts and output files."""
import hashlib
import json
import os
from pathlib import Path
import re
import sys


def option(name):
    return Path(sys.argv[sys.argv.index(name) + 1])


def marker(name, size):
    match = re.search(rf"^{name}: ([0-9a-f]{{{size}}})$", prompt, re.M)
    assert match, name
    return match[1]


def framed(name):
    pattern = rf"^(UNTRUSTED-PR-DATA-[0-9a-f]{{32}}) BEGIN {re.escape(name)}\n(.*?)\n\1 END {re.escape(name)}$"
    match = re.search(pattern, prompt, re.M | re.S)
    assert match, name
    return match[2]


def finding(fingerprint, severity):
    return {
        "fingerprint": fingerprint,
        "severity": severity,
        "line": 1,
        "path": "policy.txt",
        "body": "The changed permission permits a public override.",
    }


def trace(record):
    with (home / "fixture-trace").open("a") as trace_file:
        print(json.dumps(record), file=trace_file)


assert sys.argv[1] == "exec"
assert not any(key.startswith(("GITHUB_", "ACTIONS_", "RUNNER_")) for key in os.environ)
output = option("-o")
home = Path.home()
mode = (home / "fixture-mode").read_text().strip()
request = sys.stdin.buffer.read()
assert len(request) <= 700000, f"oversized request: {len(request)}"
prompt = request.decode()
assert "model_context_window=872000" in sys.argv
assert "mcp_servers.shipyard.required=true" in sys.argv
assert 'mcp_servers.shipyard.enabled_tools=["source"]' in sys.argv
if re.search(r"^Part ID: ", prompt, re.M):
    part_id = marker("Part ID", 64)
    start, stop = map(int, re.search(r"^Diff byte range: (\d+)\.\.(\d+)$", prompt, re.M).groups())
    raw = framed("pr.diff").encode()
    last = b"+fixture-terminal-public-override\n" in raw
    if start:
        continuation = framed("continuation-headers")
        assert continuation.startswith("diff --git a/policy.txt b/policy.txt")
        assert "\n@@ " in continuation or raw.startswith(b"@@ ")
    trace({"start": start, "stop": stop, "digest": hashlib.sha256(raw).hexdigest(),
           "bytes": len(raw), "terminal": last, "part_id": part_id})
    if last and mode == "missing":
        sys.exit(0)
    if last and mode == "failed":
        sys.exit(1)
    findings = []
    if mode == "overflow":
        findings = [finding(f"fixture-{start}-{n}", "blocking") for n in range(13)]
    elif last and mode != "rebuttal":
        findings = [finding("fixture-terminal-blocker", "nit" if mode == "slice-nit" else "blocking")]
        if mode == "duplicate":
            findings.append(finding("second-candidate", "blocking"))
    if last and mode == "mismatch":
        part_id = "0" * 64
    verdict = {"part_id": part_id, "summary": "Checked the assigned permission changes.", "findings": findings}
    assert set(json.loads(option("--output-schema").read_text())["required"]) == set(verdict)
else:
    assert "Whole-PR synthesis" in prompt, "expected an integration request"
    reports = json.loads(framed("piece-reports.json"))
    reviewed = [json.loads(line) for line in (home / "fixture-trace").read_text().splitlines()]
    assert [part["part_id"] for part in reports["parts"]] == [part["part_id"] for part in reviewed]
    assert {item["fingerprint"] for item in reports["findings"]} == (
        set() if mode == "rebuttal" else {"fixture-terminal-blocker", "second-candidate"} if mode == "duplicate"
        else {"fixture-terminal-blocker"}
    )
    trace({"synthesis": True})
    dispositions = []
    if mode == "rebuttal":
        assert "fixture-prior-blocker" in prompt and "Rebuttal: the existing deny rule still applies." in prompt
        dispositions = [
            {"fingerprint": "fixture-prior-blocker", "decision": "rebutted", "reason": "The deny rule is unchanged."}
        ]
    findings = []
    candidate = "fixture-terminal-blocker"
    dismissed = []
    if mode in ("retain", "overlap", "stale"):
        findings = [finding(candidate, "blocking")]
    if mode in ("dismiss", "additional", "overlap", "unknown", "blank", "duplicate", "extra"):
        dismissed = [{"fingerprint": candidate, "reason": "The later deny rule overrides the earlier public entry."}]
    if mode == "additional":
        findings = [finding("cross-piece-bug", "blocking")]
    if mode == "unknown":
        dismissed[0]["fingerprint"] = "outside-the-pieces"
    if mode == "blank":
        dismissed[0]["reason"] = "  "
    if mode == "duplicate":
        dismissed *= 2
    if mode == "extra":
        dismissed[0]["approved"] = True
    if mode == "downgrade":
        findings = [finding(candidate, "nit")]
    verdict = {
        "sha": marker("Head commit", 40),
        "base_sha": marker("Base commit", 40),
        "history_id": marker("History ID", 64),
        "summary": "Checked permission interactions across the change.",
        "findings": findings,
        "dispositions": dispositions,
        "dismissed": dismissed,
    }
    assert set(json.loads(option("--output-schema").read_text())["required"]) == set(verdict)
    if mode == "missing-dismissed":
        del verdict["dismissed"]
    if mode == "stale":
        history_path = Path((home / "fixture-history").read_text().strip())
        history = json.loads(history_path.read_text())
        history["comments"].append({"kind": "timeline", "id": 21, "body": "A new rebuttal arrived."})
        history_path.write_text(json.dumps(history))
output.write_text(json.dumps(verdict))
