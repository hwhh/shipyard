"""Mint the host's App tokens: queue reads and one-repository runner administration. No guest sees them."""
import base64
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time


REPO = re.compile(r"hwhh/[A-Za-z0-9._-]{1,100}")
ADMIN = {"administration": "write"}


class ReaderError(Exception):
    pass


class BalanceRefused(ReaderError):
    def __init__(self, retry, remaining, reset):
        super().__init__("GitHub refused the queue balance check")
        now = time.time()
        self.until = now + 60
        if retry.isdigit():
            self.until = max(self.until, now + int(retry))
        elif retry:
            try:
                self.until = max(self.until, parsedate_to_datetime(retry.decode("ascii")).timestamp())
            except (ValueError, OverflowError):
                pass  # A malformed header never authorizes discovery.
        if remaining == b"0" and reset.isdigit():
            self.until = max(self.until, int(reset))


def github(token, endpoint, body=None):
    # GitHub requires the Bearer scheme for App JWTs. Keep every credential on stdin.
    trailer = "\n%{http_code}"
    if endpoint == "/rate_limit":
        trailer += "\t%header{retry-after}\t%header{x-ratelimit-remaining}\t%header{x-ratelimit-reset}"
    args = ["curl", "--disable", "--silent", "--max-time", "30", "--max-filesize", "4194304",
            "--header", "@-", "--write-out", trailer]
    if body is not None:
        args.extend(["--header", "Content-Type: application/json", "--data-binary", json.dumps(body)])
    args.append("https://api.github.com/" + endpoint.lstrip("/"))
    result = subprocess.run(args, input=f"Authorization: Bearer {token}\n".encode("ascii"),
                            env={"PATH": os.environ.get("PATH", os.defpath)}, capture_output=True, timeout=30)
    data, _, status = result.stdout.rpartition(b"\n")
    if not result.returncode and endpoint == "/rate_limit":
        status, retry, remaining, reset = status.split(b"\t")
        if status in (b"403", b"429") or (retry and status.startswith((b"4", b"5"))):
            raise BalanceRefused(retry, remaining, reset)
    if result.returncode or status not in (b"200", b"201"):
        raise ReaderError("GitHub refused the App authentication request")
    try:
        response = json.loads(data)
    except ValueError:
        raise ReaderError("invalid GitHub authentication response") from None
    if not isinstance(response, dict):
        raise ReaderError("invalid GitHub authentication response")
    return response


def encoded(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def private_key(config):
    path = config / "queue-app.pem"
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise ReaderError("queue-app.pem must be a private, owner-managed regular file")
    return path


def repo_ok(repo):
    return isinstance(repo, str) and REPO.fullmatch(repo) and repo.split("/")[1] not in (".", "..")


def exact(grant, permissions):
    return grant in (permissions, {**permissions, "metadata": "read"})


def app_installation(config):
    """Sign an App JWT and return it with the configured installation ID."""
    app = json.loads((config / "queue-app.json").read_text())
    client, installation = app["client_id"], app["installation_id"]
    if not isinstance(client, str) or not re.fullmatch(r"Iv[A-Za-z0-9]{1,80}|[1-9][0-9]{0,15}", client):
        raise ReaderError("invalid queue App client ID")
    if type(installation) is not int or installation <= 0:
        raise ReaderError("invalid queue App installation ID")
    now = int(time.time())
    payload = json.dumps({"iss": client, "iat": now - 60, "exp": now + 300}).encode()
    signing = encoded(b'{"alg":"RS256","typ":"JWT"}') + b"." + encoded(payload)
    sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(private_key(config))],
                         input=signing, capture_output=True, timeout=10)
    if sig.returncode:
        raise ReaderError("could not sign with the queue App key")
    return (signing + b"." + encoded(sig.stdout)).decode("ascii"), installation


def installation_token(jwt, installation, request):
    grant = github(jwt, f"/app/installations/{installation}/access_tokens", request)
    token = grant.get("token")
    expires = datetime.fromisoformat(grant["expires_at"].replace("Z", "+00:00"))
    if (not exact(grant.get("permissions"), request["permissions"]) or not isinstance(token, str)
            or not re.fullmatch(r"[!-~]{1,8192}", token)
            or not 120 < (expires - datetime.now(timezone.utc)).total_seconds() <= 3660):
        raise ReaderError("unexpected installation token grant")
    return token, expires, grant


def admin_token(config, repo):
    """Mint a token that can only administer one repository's runners."""
    jwt, installation = app_installation(Path(config))
    request = {"repositories": [repo.split("/")[1]], "permissions": ADMIN}
    token, _, grant = installation_token(jwt, installation, request)
    rows = grant.get("repositories")
    if (not isinstance(rows, list) or len(rows) != 1 or not isinstance(rows[0], dict)
            or not isinstance(rows[0].get("full_name"), str) or rows[0]["full_name"].lower() != repo.lower()):
        raise ReaderError("runner administration token is not scoped to the one repository")
    return token


class QueueReader:
    def __init__(self, config, *, deploy=False):
        self.config = Path(config)
        self.permissions = {"actions": "read", "contents": "read"} if deploy else {"actions": "read"}
        self.token = None
        self.expires = 0
        self.members = set()
        self.reserve_until = 0
        self.empty_run_etags = {}

    @property
    def refresh_at(self):
        return self.expires - 120

    def can_reuse(self, roster):
        return self.token and self.refresh_at > time.time() and self.members.issubset(roster)

    def bearer(self, repositories):
        roster = {r.lower() for r in repositories}
        if self.can_reuse(roster):
            return self.token
        jwt, installation = app_installation(self.config)
        info = github(jwt, f"/app/installations/{installation}")
        # The same installation registers this host's runners with separately minted tokens.
        if (info.get("id") != installation or info.get("account", {}).get("login", "").lower() != "hwhh"
                or info.get("repository_selection") != "selected" or "suspended_at" not in info
                or info["suspended_at"] is not None
                or not exact(info.get("permissions"), {**self.permissions, **ADMIN})):
            raise ReaderError("queue App must have selected repositories and exactly the configured "
                              "read and runner administration permissions")
        token, expires, _ = installation_token(jwt, installation, {"permissions": self.permissions})
        # A removed repository should be reported by demand discovery. A broader grant
        # must never be entrusted to the service, even if the install was edited in GitHub.
        listing = github(token, "/installation/repositories?per_page=100")
        rows = listing.get("repositories")
        if (not isinstance(rows, list) or not rows or len(rows) != listing.get("total_count")
                or any(r.get("private") is not True or r.get("full_name", "").lower() not in roster for r in rows)):
            raise ReaderError("queue App installation contains unexpected repositories")
        self.empty_run_etags.clear()
        self.token, self.expires = token, expires.timestamp()
        self.members = {r["full_name"].lower() for r in rows}
        return token


if __name__ == "__main__":
    # ci-fresh-job.sh: print a runner administration token for one repository on stdout.
    try:
        if len(sys.argv) != 4 or sys.argv[1] != "admin-token" or not repo_ok(sys.argv[3]):
            raise ReaderError("usage: ci_fresh_reader.py admin-token CONFIG hwhh/REPO")
        print(admin_token(sys.argv[2], sys.argv[3]))
    except (ReaderError, OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired) as exc:
        sys.exit(str(exc) if isinstance(exc, ReaderError) else "runner administration token unavailable")
