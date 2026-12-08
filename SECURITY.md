# Security policy

## Reporting a vulnerability

Report privately through GitHub: the repository's **Security** tab, then **Report a vulnerability**
(private vulnerability reporting). Do not open a public issue or PR for a vulnerability.

Include what you found, how to reproduce it and the commit you tested.

## Scope

In scope: the reusable workflows and actions under `.github/`, the scripts under `scripts/`, the
`ci-build-worker` under `cmd/`, and the templates under `templates/`, where a flaw could let untrusted
pull-request code reach a credential, a self-hosted runner outside its isolation, or a release.

Out of scope: vulnerabilities in GitHub, GitHub Actions or other tools Shipyard configures (report those to
their vendors), a consumer's own workflows, and anything that needs an attacker who already controls the
repository owner's account or runner hosts.

Only the latest `main` is supported.
