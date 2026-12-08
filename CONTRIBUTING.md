# Contributing

Changes land as pull requests against `main`. CI (`shipyard-ci`) must pass; see [AGENTS.md](AGENTS.md) for
the repository's rules.

## Publication gate

- **Every PR is checked for private data:** `tests/publish-gate.sh` runs a one-commit snapshot of the tree
  through `scripts/publish_gate.py` with synthetic terms, and fails on any finding that is not listed, with a
  reason, in [`docs/publish-allowlist.json`](docs/publish-allowlist.json). An allowlist entry is the digest of
  one exact line, so editing that line needs a new entry.
- **The gate is vendored:** `scripts/publish_gate.py` is a verbatim copy of `scripts/publish_gate.py` from
  the public Lattice repository at commit `6a3a037a28277d0ea5de1ed058d19faeac1af709`, sha256
  `573a174dc4d92323acaaaa369ffad22e02d146a80afed3750377118492c68831`. Change it only by re-copying a newer
  upstream version and updating this note.

## Before making a fresh history public (maintainers)

Run the gate on the exact repository and refs that will become public: a fresh one-commit root, with your
private terms file kept outside the repo, and `--expect-root` and `--expect-tree` set to that root commit and
its tree:

```
python3 -I scripts/publish_gate.py --repo <fresh-root-repo> --terms <private-terms-file> \
  --allow docs/publish-allowlist.json --expect-root <root-sha> --expect-tree <tree-sha>
```

It must exit 0 before any visibility change. The CI proof checks committed content with synthetic terms only;
it does not check history or your private terms.
