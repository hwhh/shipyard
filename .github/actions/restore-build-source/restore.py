"""Restore the shallow Git bundle written by prepare-build-source.yml."""

import hashlib
import os
import re
import subprocess
from pathlib import Path


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args], text=True).strip()


def main():
    bundle = Path("download/source.bundle").resolve()
    sha = os.environ["CHECKOUT_SHA"]
    tag = os.environ["TAG"]
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("Invalid checkout SHA")
    if tag and not re.fullmatch(r"v?(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}", tag):
        raise ValueError("Invalid version tag")

    digest = hashlib.sha256()
    with bundle.open("rb") as payload:
        for block in iter(lambda: payload.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != os.environ["PAYLOAD_SHA256"]:
        raise ValueError("Prepared source digest mismatch")

    bare = Path("source.git").resolve()
    checkout = Path("checkout").resolve()
    git(".", "init", "-q", "--bare", "--template=", "--initial-branch=source", str(bare))
    refs = ["refs/heads/source"]
    if tag:
        refs.append("refs/tags/" + tag)
    advertised = dict(line.split(" ", 1)[::-1] for line in git(bare, "bundle", "list-heads", str(bundle)).splitlines())
    if set(advertised) != set(refs) or advertised["refs/heads/source"] != sha:
        raise ValueError("Prepared bundle refs or commit mismatch")

    # Bundles retain object IDs but do not carry the source repo's shallow boundary.
    (bare / "shallow").write_text(sha + "\n", encoding="ascii")
    git(bare, "fetch", "-q", "--no-tags", "--no-write-fetch-head", str(bundle), *(f"{ref}:{ref}" for ref in refs))
    git(bare, "fsck", "--full", "--strict")
    if git(bare, "rev-parse", "HEAD") != sha or git(bare, "rev-list", "--all", "--count") != "1":
        raise ValueError("Prepared repository does not contain the expected single commit")
    if tag and git(bare, "rev-parse", refs[1] + "^{commit}") != sha:
        raise ValueError("Prepared tag commit mismatch")

    git(".", "clone", "-q", "--depth=1", "--template=", bare.as_uri(), str(checkout))
    if git(checkout, "rev-parse", "HEAD") != sha:
        raise ValueError("Restored checkout SHA mismatch")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as outputs:
        print(f"bare_dir={bare}", f"checkout_dir={checkout}", sep="\n", file=outputs)


if __name__ == "__main__":
    main()
