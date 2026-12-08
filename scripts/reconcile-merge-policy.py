#!/usr/bin/env python3
"""Reconcile an owner's GitHub.com merge policy with their current gh login."""

import argparse
import copy
from datetime import datetime, timezone
import json
import re
import subprocess
import sys


INVENTORY = """
query($cursor: String) {
  viewer {
    login databaseId
    repositories(first: 25, affiliations: [OWNER], ownerAffiliations: [OWNER], after: $cursor) {
      totalCount
      pageInfo { hasNextPage endCursor }
      nodes {
        id nameWithOwner isArchived isDisabled viewerPermission allowUpdateBranch
        owner { __typename login ... on User { databaseId } }
        branchProtectionRules(first: 1) { totalCount }
        rulesets(first: 25, includeParents: true, targets: [BRANCH]) {
          pageInfo { hasNextPage }
          nodes {
            databaseId target enforcement
            source { __typename ... on Repository { id nameWithOwner } }
          }
        }
      }
    }
  }
}
"""
ROLE_ACTORS = {"RepositoryRole", "OrganizationAdmin", "EnterpriseOwner", "EnterpriseRole"}


class PolicyError(Exception):
    pass


class WriteError(Exception):
    pass


def require(valid, message):
    if not valid:
        raise PolicyError(message)


def field(record, key, kind):
    value = record.get(key) if isinstance(record, dict) else None
    require(type(value) is kind, f"missing or invalid {key}")
    return value


def api(endpoint, method="GET", body=None):
    args = ["gh", "api", "--hostname", "github.com", "--method", method, endpoint]
    if body is not None:
        args.extend(["--input", "-"])
    try:
        result = subprocess.run(
            args,
            input=json.dumps(body) if body is not None else "",
            capture_output=True,
            encoding="utf-8",
            timeout=60,
        )
    except (OSError, UnicodeError, subprocess.TimeoutExpired) as error:
        raise PolicyError(f"{method} {endpoint} could not complete ({type(error).__name__})") from None
    require(result.returncode == 0, f"{method} {endpoint} failed (gh exit {result.returncode})")
    try:
        return json.loads(result.stdout)
    except ValueError:
        raise PolicyError(f"{method} {endpoint} returned invalid JSON") from None


def inventory(expected_owner):
    owner_id = None
    total = None
    cursor = None
    cursors = set()
    repos = {}
    repo_ids = set()
    while True:
        response = api("graphql", "POST", {"query": INVENTORY, "variables": {"cursor": cursor}})
        require(isinstance(response, dict) and "errors" not in response, "GitHub GraphQL inventory failed")
        viewer = field(field(response, "data", dict), "viewer", dict)
        require(viewer.get("login") == expected_owner, "authenticated viewer does not match --owner")
        viewer_id = field(viewer, "databaseId", int)
        require(viewer_id > 0 and owner_id in (None, viewer_id), "authenticated viewer ID changed or is invalid")
        owner_id = viewer_id
        page = field(viewer, "repositories", dict)
        count = field(page, "totalCount", int)
        require(count >= 0 and total in (None, count), "repository inventory count changed or is invalid")
        total = count
        for repo in field(page, "nodes", list):
            name = field(repo, "nameWithOwner", str)
            account, _, repo_name = name.partition("/")
            require(account == expected_owner and re.fullmatch(r"[A-Za-z0-9_.-]+", repo_name)
                    and repo_name not in (".", ".."), "invalid repository name or owner in inventory")
            owner = field(repo, "owner", dict)
            require(owner.get("__typename") == "User" and owner.get("login") == expected_owner
                    and field(owner, "databaseId", int) == owner_id, f"{name} has an unexpected owner")
            repo_id = field(repo, "id", str)
            require(repo_id and repo_id not in repo_ids and name not in repos,
                    f"{name} has a missing or duplicate repository ID or name")
            repo_ids.add(repo_id)
            repos[name] = repo

        page_info = field(page, "pageInfo", dict)
        if not field(page_info, "hasNextPage", bool):
            require(len(repos) == total, "repository inventory is incomplete")
            return owner_id, repos
        cursor = field(page_info, "endCursor", str)
        require(cursor and cursor not in cursors and len(repos) < total, "invalid repository inventory cursor")
        cursors.add(cursor)


def ruleset_ids(repo, name, report):
    classic_count = field(field(repo, "branchProtectionRules", dict), "totalCount", int)
    require(classic_count >= 0, "invalid classic branch protection count")
    if classic_count:
        report(name, f"{classic_count} classic branch protection rule(s) require manual review")

    connection = field(repo, "rulesets", dict)
    require(not field(field(connection, "pageInfo", dict), "hasNextPage", bool),
            "branch ruleset inventory is incomplete")
    ids = set()
    for ruleset in field(connection, "nodes", list):
        target = field(ruleset, "target", str)
        enforcement = field(ruleset, "enforcement", str)
        require(target in {"BRANCH", "PUSH", "REPOSITORY", "TAG"}
                and enforcement in {"ACTIVE", "DISABLED", "EVALUATE"}, "unknown ruleset target or enforcement")
        if target != "BRANCH" or enforcement != "ACTIVE":
            continue
        ruleset_id = field(ruleset, "databaseId", int)
        require(ruleset_id > 0, "invalid ruleset ID")
        source = field(ruleset, "source", dict)
        if source.get("__typename") != "Repository" or source.get("id") != repo["id"]:
            report(name, f"ruleset {ruleset_id} is inherited or has an unverifiable source")
            continue
        require(source.get("nameWithOwner") == name and ruleset_id not in ids,
                f"ruleset {ruleset_id} has an unexpected source or duplicate ID")
        ids.add(ruleset_id)
    return sorted(ids)


def read_ruleset(endpoint, name, ruleset_id):
    ruleset = api(endpoint)
    require(field(ruleset, "id", int) == ruleset_id and ruleset.get("source_type") == "Repository"
            and ruleset.get("source") == name and ruleset.get("target") == "branch"
            and ruleset.get("enforcement") == "active", "ruleset identity, target, or enforcement changed")
    return {
        "name": field(ruleset, "name", str),
        "conditions": field(ruleset, "conditions", dict),
        "rules": field(ruleset, "rules", list),
        "bypass_actors": field(ruleset, "bypass_actors", list),
    }


def desired_ruleset(policy, owner_id, report_role):
    desired = copy.deepcopy(policy)
    for rule in desired["rules"]:
        if field(rule, "type", str) == "required_status_checks":
            params = field(rule, "parameters", dict)
            field(params, "strict_required_status_checks_policy", bool)
            for check in field(params, "required_status_checks", list):
                field(check, "context", str)
            params["strict_required_status_checks_policy"] = False

    owner_actor = None
    for actor in desired["bypass_actors"]:
        actor_type = field(actor, "actor_type", str)
        mode = field(actor, "bypass_mode", str)
        require(actor_type and mode and "actor_id" in actor, "incomplete bypass actor")
        actor_id = actor["actor_id"]
        require(type(actor_id) is int or (actor_id is None and actor_type != "User"), "invalid bypass actor ID")
        if actor_type in ROLE_ACTORS and mode in {"always", "exempt"}:
            report_role(f"{actor_type} {actor_id} has {mode} bypass and may also cover the owner")
        if actor_type == "User" and actor_id == owner_id:
            require(owner_actor is None, "duplicate owner bypass actor")
            owner_actor = actor

    if owner_actor is None:
        desired["bypass_actors"].append(
            {"actor_type": "User", "actor_id": owner_id, "bypass_mode": "pull_request"}
        )
    else:
        owner_actor["bypass_mode"] = "pull_request"
    return desired


def same_policy_field(key, actual, expected):
    if key in {"rules", "bypass_actors"}:
        # GitHub may return these sets in a different order.
        return sorted(json.dumps(item, sort_keys=True) for item in actual) == sorted(
            json.dumps(item, sort_keys=True) for item in expected
        )
    return json.dumps(actual, sort_keys=True) == json.dumps(expected, sort_keys=True)


def write_and_verify(endpoint, method, body, verify):
    try:
        api(endpoint, method, body)
        verify()
    except PolicyError as error:
        raise WriteError(f"{endpoint} write outcome unverified ({error})") from None


def reconcile_ruleset(name, ruleset_id, owner_id, apply, report):
    label = f"{name} ruleset {ruleset_id}"
    endpoint = f"repos/{name}/rulesets/{ruleset_id}"
    current = read_ruleset(endpoint, name, ruleset_id)
    desired = desired_ruleset(current, owner_id, lambda issue: report(label, issue))
    patch = {key: desired[key] for key in ("rules", "bypass_actors") if desired[key] != current[key]}
    if not patch:
        return 0
    if apply:
        def verify():
            actual = read_ruleset(endpoint, name, ruleset_id)
            for key in desired:
                require(same_policy_field(key, actual[key], desired[key]), f"readback mismatch in {key}")

        write_and_verify(endpoint, "PUT", patch, verify)
    action = "Updated and verified" if apply else "Would update"
    print(f"{action} {label} ({', '.join(patch)})", flush=True)
    return 1


def read_update_prompt(endpoint, name, repo_id, owner_id):
    repo = api(endpoint)
    owner = field(repo, "owner", dict)
    require(repo.get("node_id") == repo_id and repo.get("full_name") == name
            and owner.get("type") == "User" and owner.get("login") == name.split("/")[0]
            and field(owner, "id", int) == owner_id, "repository identity or owner changed")
    require(field(field(repo, "permissions", dict), "admin", bool), "repository admin access is required")
    require(not field(repo, "archived", bool) and not field(repo, "disabled", bool),
            "repository was archived or disabled")
    return field(repo, "allow_update_branch", bool)


def reconcile_update_prompt(name, repo_id, owner_id, apply):
    endpoint = f"repos/{name}"
    if not read_update_prompt(endpoint, name, repo_id, owner_id):
        return 0
    if apply:
        def verify():
            require(not read_update_prompt(endpoint, name, repo_id, owner_id),
                    "readback still allows optional Update branch suggestions")

        write_and_verify(endpoint, "PATCH", {"allow_update_branch": False}, verify)
    action = "Updated and verified" if apply else "Would update"
    print(f"{action} {name} (allow_update_branch)", flush=True)
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--owner", required=True, help="expected GitHub.com login")
    parser.add_argument("--apply", action="store_true", help="write changes (default is dry run)")
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?", args.owner):
        parser.error("--owner must be a GitHub login")

    issues = 0
    changes = 0
    active = 0

    def report(label, issue):
        nonlocal issues
        issues += 1
        print(f"{label}: {issue}", file=sys.stderr)

    try:
        owner_id, repos = inventory(args.owner)
        for name, repo in repos.items():
            try:
                if field(repo, "isArchived", bool) or field(repo, "isDisabled", bool):
                    continue
                active += 1
                require(repo.get("viewerPermission") == "ADMIN", "repository admin access is required")
            except PolicyError as error:
                report(name, error)
                continue

            try:
                ids = ruleset_ids(repo, name, report)
            except PolicyError as error:
                report(name, error)
                ids = []
            for ruleset_id in ids:
                try:
                    changes += reconcile_ruleset(name, ruleset_id, owner_id, args.apply, report)
                except PolicyError as error:
                    report(f"{name} ruleset {ruleset_id}", error)
            try:
                if field(repo, "allowUpdateBranch", bool):
                    changes += reconcile_update_prompt(name, repo["id"], owner_id, args.apply)
            except PolicyError as error:
                report(name, error)
    except (PolicyError, WriteError) as error:
        report("Reconciliation stopped", error)

    mode = "Apply" if args.apply else "Dry run"
    timestamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
    print(f"{timestamp} {mode}: {active} active repositories checked, {changes} change(s), {issues} issue(s)")
    return int(issues > 0)


if __name__ == "__main__":
    sys.exit(main())
