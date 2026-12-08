#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/gh" <<'PY'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

state_path = Path(os.environ["TEST_GH_STATE"])
state = json.loads(state_path.read_text())
args = sys.argv[1:]
assert args[:4] == ["api", "--hostname", "github.com", "--method"], args
method, endpoint = args[4:6]
if method == "GET":
    assert args[6:] == [], args
else:
    assert args[6:] == ["--input", "-"], args
    body = json.load(sys.stdin)

if endpoint == "graphql":
    assert method == "POST"
    query = "".join(body["query"].split())
    assert "repositories(first:25,affiliations:[OWNER],ownerAffiliations:[OWNER],after:$cursor)" in query
    assert "rulesets(first:25,includeParents:true,targets:[BRANCH])" in query
    assert "branchProtectionRules(first:1){totalCount}" in query
    result = state["pages"]["first" if body["variables"]["cursor"] is None else body["variables"]["cursor"]]
else:
    result = state["rest"][endpoint]
    if method != "GET":
        assert method in {"PUT", "PATCH"}
        state["writes"].append([method, endpoint, body])
        result.update(body)
        if state.get("corrupt_readback"):
            result["conditions"] = {"ref_name": {"include": ["refs/heads/wrong"], "exclude": []}}
        state_path.write_text(json.dumps(state))

print(json.dumps(result))
PY
chmod +x "$TMP/gh"

python3 - "$ROOT/scripts/reconcile-merge-policy.py" "$TMP" <<'PY'
import copy
import json
import os
from pathlib import Path
import subprocess
import sys

script, temp = sys.argv[1:]
store = Path(temp) / "state.json"
env = dict(os.environ, PATH=f"{temp}{os.pathsep}{os.environ['PATH']}", TEST_GH_STATE=str(store))
owner = {"__typename": "User", "login": "hwhh", "databaseId": 42}
owner_actor = {"actor_type": "User", "actor_id": 42, "bypass_mode": "pull_request"}
repo_endpoint = "repos/hwhh/unprotected"
mixed_endpoint = "repos/hwhh/protected/rulesets/7"
actor_endpoint = "repos/hwhh/protected/rulesets/8"
checks_endpoint = "repos/hwhh/protected/rulesets/9"
viewer_fields = {"login": "hwhh", "databaseId": 42}


def repo(name, **extra):
    return {
        "id": f"REPO_{name}",
        "nameWithOwner": f"hwhh/{name}",
        "isArchived": False,
        "isDisabled": False,
        "viewerPermission": "ADMIN",
        "allowUpdateBranch": False,
        "owner": dict(owner),
        "branchProtectionRules": {"totalCount": 0},
        "rulesets": {"nodes": [], "pageInfo": {"hasNextPage": False}},
        **extra,
    }


def inventory_ruleset(rule_id, target="BRANCH", enforcement="ACTIVE", source=None):
    return {
        "databaseId": rule_id, "target": target, "enforcement": enforcement,
        "source": source or {
            "__typename": "Repository", "id": "REPO_protected", "nameWithOwner": "hwhh/protected",
        },
    }


def rest_ruleset(rule_id, rules, actors):
    return {
        "id": rule_id, "source_type": "Repository", "source": "hwhh/protected",
        "target": "branch", "enforcement": "active", "name": f"policy {rule_id}",
        "conditions": {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": ["refs/heads/preview"]}},
        "rules": rules, "bypass_actors": actors,
    }


def page(repos, count, next_cursor=None):
    return {"data": {"viewer": {
        **viewer_fields,
        "repositories": {"nodes": repos, "totalCount": count, "pageInfo": {
            "hasNextPage": next_cursor is not None, "endCursor": next_cursor,
        }},
    }}}


def fixture():
    protected = repo("protected")
    protected["rulesets"]["nodes"] = [
        inventory_ruleset(7), inventory_ruleset(8), inventory_ruleset(9),
        inventory_ruleset(10, target="PUSH"), inventory_ruleset(11, target="TAG"),
        inventory_ruleset(12, enforcement="DISABLED"),
    ]
    first = [
        protected,
        repo("archived", isArchived=True, allowUpdateBranch=True),
        repo("disabled", isDisabled=True, allowUpdateBranch=True),
        repo("pristine"),
    ]
    second = [repo("unprotected", allowUpdateBranch=True)]
    status_rule = {"type": "required_status_checks", "parameters": {
        "strict_required_status_checks_policy": True,
        "do_not_enforce_on_create": True,
        "required_status_checks": [{"context": "ci", "integration_id": 901}, {"context": "review"}],
    }}
    review_rule = {"type": "pull_request", "parameters": {
        "required_approving_review_count": 2, "dismiss_stale_reviews_on_push": True,
    }}
    other_actor = {"actor_type": "Integration", "actor_id": 42, "bypass_mode": "always"}
    return {
        "pages": {"first": page(first, 5, "second"), "second": page(second, 5)},
        "rest": {
            mixed_endpoint: rest_ruleset(7, [status_rule, review_rule, {"type": "deletion"}],
                                         [dict(owner_actor, bypass_mode="always"), other_actor]),
            actor_endpoint: rest_ruleset(8, [review_rule], [other_actor]),
            checks_endpoint: rest_ruleset(9, [status_rule], [owner_actor]),
            repo_endpoint: {
                "node_id": "REPO_unprotected", "full_name": "hwhh/unprotected",
                "owner": {"type": "User", "id": 42, "login": "hwhh"},
                "permissions": {"admin": True}, "archived": False, "disabled": False,
                "allow_update_branch": True, "allow_auto_merge": True,
            },
        },
        "writes": [],
    }


def run(state, *, flags=("--apply",), status=0, owner_arg="hwhh"):
    store.write_text(json.dumps(state))
    args = [sys.executable, script, "--owner", owner_arg, *flags]
    result = subprocess.run(args, text=True, capture_output=True, env=env)
    assert result.returncode == status, (result.returncode, result.stdout, result.stderr)
    return json.loads(store.read_text())


initial = fixture()
dry = run(initial, flags=())
assert dry == initial
assert run(initial, flags=("--app",), status=2) == initial

expected = copy.deepcopy(initial["rest"])
expected[mixed_endpoint]["rules"][0]["parameters"]["strict_required_status_checks_policy"] = False
expected[mixed_endpoint]["bypass_actors"][0] = owner_actor
expected[actor_endpoint]["bypass_actors"].append(owner_actor)
expected[checks_endpoint]["rules"][0]["parameters"]["strict_required_status_checks_policy"] = False
expected[repo_endpoint]["allow_update_branch"] = False
applied = run(initial)
assert applied["rest"] == expected
assert applied["writes"] == [
    ["PUT", mixed_endpoint, {key: expected[mixed_endpoint][key] for key in ("rules", "bypass_actors")}],
    ["PUT", actor_endpoint, {"bypass_actors": expected[actor_endpoint]["bypass_actors"]}],
    ["PUT", checks_endpoint, {"rules": expected[checks_endpoint]["rules"]}],
    ["PATCH", repo_endpoint, {"allow_update_branch": False}],
]
applied["writes"] = []
assert run(applied) == applied

assert run(initial, owner_arg="someone-else", status=1) == initial
for field, value in [("login", "someone-else"), ("databaseId", 43)]:
    bad = fixture()
    bad["pages"]["second"]["data"]["viewer"][field] = value
    assert run(bad, status=1) == bad

bad = fixture()
second_repo = bad["pages"]["second"]["data"]["viewer"]["repositories"]["nodes"][0]
second_repo["owner"]["databaseId"] = 43
assert run(bad, status=1) == bad

# A linked REST URL can resolve to a different owner after a transfer.
bad = copy.deepcopy(applied)
bad["rest"][mixed_endpoint]["source"] = "someone-else/protected"
bad["rest"][repo_endpoint]["full_name"] = "someone-else/unprotected"
bad["rest"][repo_endpoint]["allow_update_branch"] = True
assert run(bad, status=1) == bad

bad = copy.deepcopy(applied)
bad["rest"][mixed_endpoint]["rules"][0]["parameters"]["strict_required_status_checks_policy"] = True
del bad["rest"][mixed_endpoint]["bypass_actors"]
assert run(bad, status=1) == bad

bad = copy.deepcopy(applied)
protected = bad["pages"]["first"]["data"]["viewer"]["repositories"]["nodes"][0]
protected["branchProtectionRules"]["totalCount"] = 1
protected["rulesets"]["nodes"].append(inventory_ruleset(10, source={"__typename": "Organization"}))
assert run(bad, status=1) == bad

bad = fixture()
protected = bad["pages"]["first"]["data"]["viewer"]["repositories"]["nodes"][0]
protected["rulesets"]["pageInfo"]["hasNextPage"] = True
bad["rest"][repo_endpoint]["allow_update_branch"] = False
assert run(bad, status=1) == bad

bad = fixture()
protected = bad["pages"]["first"]["data"]["viewer"]["repositories"]["nodes"][0]
protected["viewerPermission"] = "WRITE"
bad["rest"][repo_endpoint]["allow_update_branch"] = False
assert run(bad, status=1) == bad

bad = copy.deepcopy(applied)
role_actor = {"actor_type": "RepositoryRole", "actor_id": 5, "bypass_mode": "exempt"}
bad["rest"][mixed_endpoint]["bypass_actors"].append(role_actor)
assert run(bad, status=1) == bad

bad = fixture()
bad["corrupt_readback"] = True
result = run(bad, status=1)
assert len(result["writes"]) == 1 and result["writes"][0][1] == mixed_endpoint
print("Reconciler passes pagination, sparse updates, dry-run, idempotence, and unsafe input checks.")
PY
