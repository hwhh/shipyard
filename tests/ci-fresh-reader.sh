#!/usr/bin/env bash
# Exercise the production signing path with a disposable key and a GitHub API process boundary.
set -euo pipefail
umask 077
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
root=$(cd "$(dirname "$0")/.." && pwd)
openssl genrsa -out "$tmp/queue-app.pem" 2048 2>/dev/null
openssl rsa -in "$tmp/queue-app.pem" -pubout -out "$tmp/public.pem" 2>/dev/null
printf '{"client_id":"IvTest","installation_id":7}\n' > "$tmp/queue-app.json"

cat > "$tmp/curl" <<'PY'
#!/usr/bin/env python3
import base64, json, os, subprocess, sys, time
from datetime import datetime, timedelta, timezone
from pathlib import Path

here = Path(__file__).parent
args = sys.argv[1:]
assert args[0] == "--disable" and not set(args) & {"-L", "--location", "--location-trusted"}
assert args[args.index("--max-time") + 1] == "30"
assert args[args.index("--write-out") + 1] == "\n%{http_code}"
assert args[args.index("--header") + 1] == "@-"
assert args[-1].startswith("https://api.github.com/")
endpoint = args[-1].removeprefix("https://api.github.com")
auth = sys.stdin.read()
assert auth.startswith("Authorization: Bearer ") and auth.splitlines() == [auth.rstrip("\n")]
token = auth.removeprefix("Authorization: Bearer ").rstrip("\n")
assert token and all(token not in arg for arg in args) and token not in os.environ.values()
assert "GH_HOST" not in os.environ
case = (here / "case").read_text() if (here / "case").exists() else ""
with (here / "calls").open("a") as count:
    print(endpoint, file=count)
permissions = {"actions": "read", "metadata": "read"}
if case.startswith("deploy"):
    permissions["contents"] = "read"
if case == "deploy-write":
    permissions["contents"] = "write"
if endpoint.startswith("/app/installations/"):
    def decode(value):
        return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
    header, payload, signature = token.split(".")
    assert json.loads(decode(header)) == {"alg":"RS256","typ":"JWT"}
    claims = json.loads(decode(payload))
    assert claims["iss"] == "IvTest" and claims["iat"] <= time.time() < claims["exp"] <= time.time() + 600
    (here / "signature").write_bytes(decode(signature))
    subprocess.run(["openssl", "dgst", "-sha256", "-verify", str(here / "public.pem"),
                    "-signature", str(here / "signature")], input=(header + "." + payload).encode(),
                   stdout=subprocess.DEVNULL, check=True)
if endpoint == "/app/installations/7":
    if case == "app-grant":
        permissions["actions"] = "write"
    response = {"id":7, "account":{"login":"hwhh"}, "repository_selection":"selected",
                "suspended_at": None, "permissions":{**permissions, "administration":"write"}}
elif endpoint == "/app/installations/7/access_tokens":
    assert "Content-Type: application/json" in args
    requested = {"actions": "read", "contents": "read"} if case.startswith("deploy") else {"actions": "read"}
    assert json.loads(args[args.index("--data-binary") + 1]) == {"permissions":requested}
    if case == "token-grant":
        permissions["contents"] = "read"
    expires = datetime.now(timezone.utc) + timedelta(minutes=60)
    response = {"token":"test-reader", "expires_at":expires.isoformat(), "permissions":permissions}
elif endpoint == "/installation/repositories?per_page=100":
    assert token == "test-reader"
    repo = "hwhh/unlisted" if case == "unlisted" else "hwhh/reviewer"
    response = {"total_count":2 if case == "partial" else 1,
                "repositories":[{"full_name":repo,"private":case != "public"}]}
else:
    sys.exit(3)
if case == "wrong-shape":
    response = []
print("invalid" if case == "invalid-json" else json.dumps(response))
status = "201" if "--data-binary" in args else "200"
sys.stdout.write("302" if case == "redirect" else status)
PY
chmod 700 "$tmp/curl"
ln -s /usr/bin/false "$tmp/gh"
PATH="$tmp:$PATH" PYTHONPATH="$root/scripts" PYTHONDONTWRITEBYTECODE=1 GH_HOST=example.invalid python3 - "$tmp" <<'PY'
import sys
from pathlib import Path
from ci_fresh_reader import QueueReader, ReaderError

here = Path(sys.argv[1])
roster = ["hwhh/reviewer", "hwhh/missing"]
reader = QueueReader(here)
assert reader.bearer(roster) == reader.bearer(roster) == "test-reader"
assert len((here / "calls").read_text().splitlines()) == 3
def refused(reader, repos):
    try:
        reader.bearer(repos)
    except ReaderError:
        return
    raise AssertionError("unexpected grant accepted")
refused(reader, ["hwhh/missing"])  # Cached token covered a removed member.
for case in ("app-grant", "token-grant", "unlisted", "public", "partial", "redirect", "invalid-json", "wrong-shape"):
    (here / "case").write_text(case)
    refused(QueueReader(here), roster)
(here / "case").write_text("deploy")
assert QueueReader(here, deploy=True).bearer(roster) == "test-reader"
refused(QueueReader(here), roster)
(here / "case").write_text("deploy-write")
refused(QueueReader(here, deploy=True), roster)
(here / "case").write_text("")
refused(QueueReader(here, deploy=True), roster)
(here / "queue-app.pem").chmod(0o644)
before = (here / "calls").read_bytes()
refused(QueueReader(here), roster)
assert (here / "calls").read_bytes() == before
print("PASS Bearer authentication, queue App signature, selected private grant, reuse and rejected responses")
PY
