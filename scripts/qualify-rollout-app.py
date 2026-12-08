#!/usr/bin/env python3
"""Owner-run pre-merge qualification. Mint, preview and revoke one target at a time."""

import argparse
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
ACTION = "bcd2ba49218906704ab6c1aa796996da409d3eb1"
# The canary stage reads this repo's workflow runs with an Actions read grant.
CANARY = None  # set by main() from SHIPYARD_CANARY_REPO


def required_env(name):
    value = os.environ.get(name, "")
    if not value:
        raise SystemExit(f"{name} is required")
    return value


def run(args, env, cwd):
    # The Action emits runner masking commands containing the token on stdout.
    # Child output (including errors) must never reach the terminal.
    result = subprocess.run(args, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    if result.returncode:
        raise SystemExit(f"{Path(args[0]).name} failed (exit {result.returncode})")
    return result.stdout


def qualify(repo, client_id, key, target, env, temp):
    output = temp / "action-output"
    output.write_text("")
    # Outside Actions, the owner process performs the post-job revocation itself.
    mint = {**env, "GITHUB_REPOSITORY": repo, "GITHUB_REPOSITORY_OWNER": repo.split("/")[0],
            "GITHUB_OUTPUT": str(output), "INPUT_CLIENT-ID": client_id, "INPUT_PRIVATE-KEY": key,
            "INPUT_OWNER": repo.split("/")[0], "INPUT_REPOSITORIES": repo,
            "INPUT_PERMISSION-CONTENTS": "write", "INPUT_PERMISSION-PULL-REQUESTS": "write",
            "INPUT_PERMISSION-WORKFLOWS": "write", "INPUT_SKIP-TOKEN-REVOKE": "true",
            "INPUT_GITHUB-API-URL": "https://api.github.com"}
    if repo == CANARY:
        # GitHub refuses the mint until the owner grants the App Actions read.
        mint["INPUT_PERMISSION-ACTIONS"] = "read"
    run(["node", temp / "dist/main.cjs"], mint, temp)
    lines = output.read_text().splitlines()
    output.unlink()
    token = next((lines[i + 1] for i, line in enumerate(lines[:-1]) if line.startswith("token<<")), "")
    if not token or not re.fullmatch(r"[!-~]+", token):
        raise SystemExit("Action did not return a token")
    auth = {**env, "GH_TOKEN": token}
    try:
        listing = json.loads(run(["gh", "api", "/installation/repositories?per_page=2"], auth, temp))
        if listing.get("total_count") != 1 or [r["full_name"].lower() for r in listing["repositories"]] != [repo.lower()]:
            raise SystemExit("unexpected installation token repository scope")
        if repo == CANARY:
            run(["gh", "api", f"repos/{repo}/actions/runs?per_page=1", "--silent"], auth, temp)
        settings = json.loads(run(["gh", "api", f"repos/{repo}"], auth, temp))
        if settings.get("allow_auto_merge") is not True or settings.get("allow_squash_merge") is not True:
            raise SystemExit("consumer must allow auto-merge and squash merging")
        # The same entry point as the live job, with its explicit no-push/no-PR mode.
        run([ROOT / "scripts/rollout-consumers.sh", "--sha", target, "--repo", repo, "--dry-run"],
            auth, ROOT)
    finally:
        run(["gh", "api", "--method", "DELETE", "/installation/token", "--silent"], auth, temp)
    print(f"{repo}: single-target grant, dry run and revocation passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client_id")
    parser.add_argument("private_key", type=Path, help="original owner-only PEM file")
    args = parser.parse_args()
    roster_file = Path(required_env("SHIPYARD_CONSUMERS_FILE"))
    if not roster_file.is_file() or roster_file.stat().st_size == 0:
        raise SystemExit("SHIPYARD_CONSUMERS_FILE must name the operator's non-empty consumer roster")
    canary = required_env("SHIPYARD_CANARY_REPO")
    info = args.private_key.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        parser.error("the PEM must be a private regular file owned by this user")
    try:
        roster = json.loads(roster_file.read_text())
    except ValueError:
        raise SystemExit("invalid consumer registry") from None
    if not isinstance(roster, list) or not roster or not all(
        isinstance(r, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}", r)
        for r in roster
    ) or len({r.lower() for r in roster}) != len(roster):
        raise SystemExit("invalid consumer registry")
    global CANARY
    CANARY = next((r for r in roster if r.lower() == canary.lower()), None)
    if CANARY is None:
        raise SystemExit("SHIPYARD_CANARY_REPO must be one of the roster entries")

    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="shipyard-rollout-check-") as directory:
        temp = Path(directory)
        # gh auth setup-git and all temporary clones use an isolated home.
        env = {"HOME": directory, "TMPDIR": directory, "PATH": os.environ["PATH"],
               "GH_HOST": "github.com", "GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0",
               "SHIPYARD_CONSUMERS_FILE": str(roster_file.resolve())}
        target = run(["git", "rev-parse", "refs/remotes/origin/main"], env, ROOT).decode().strip()
        run(["git", "init", "--quiet"], env, temp)
        run(["git", "fetch", "--depth=1", "https://github.com/actions/create-github-app-token.git", ACTION],
            env, temp)
        run(["git", "checkout", "--quiet", "--detach", ACTION], env, temp)
        key = args.private_key.read_text()
        for repo in roster:
            print(f"Checking {repo}", flush=True)
            qualify(repo, args.client_id, key, target, env, temp)


if __name__ == "__main__":
    main()
