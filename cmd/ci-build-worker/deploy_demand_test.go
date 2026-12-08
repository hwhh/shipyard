package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

// Synthetic enrollments in the policy file's format; they mirror the shapes the real policy uses.
const testPolicy = `{
  "example-org/tag-lib": {"id": 1001, "branch": "main", "workflows": {
    "publish.yml": {"jobs": ["publish"], "events": ["workflow_run"], "tagSignal": true, "lane": "ci-deploy-vm-02"}}},
  "example-org/fabric-lib": {"id": 1002, "branch": "release-line", "workflows": {
    "publish.yml": {"jobs": ["Verify and publish prerelease"], "events": ["workflow_run"], "tagSignal": true, "lane": "ci-deploy-vm-02"}}},
  "example-org/branch-lib": {"id": 1003, "branch": "main", "workflows": {
    "publish.yml": {"jobs": ["publish"], "events": ["push", "workflow_dispatch"], "ownerDispatch": true, "lane": "ci-deploy-vm-02"}}},
  "example-org/site": {"id": 1004, "branch": "main", "workflows": {
    "deploy.yml": {"jobs": ["deploy"], "events": ["push", "workflow_dispatch"], "ownerDispatch": true, "lane": "ci-deploy-vm-02"}}},
  "example-org/app-two": {"id": 1005, "branch": "main", "workflows": {
    "auto-fix.yml": {"jobs": ["fix"], "events": ["issue_comment", "workflow_run"], "lane": "ci-deploy-vm-02"},
    "release.yml": {"jobs": ["trigger-onprem"], "events": ["push", "workflow_dispatch"], "lane": "ci-deploy-vm-02"}}},
  "example-org/app-one": {"id": 1006, "branch": "main", "workflows": {
    "auto-fix.yml": {"jobs": ["fix"], "events": ["issue_comment", "workflow_run"], "lane": "ci-deploy-vm-02"},
    "bug-sweep.yml": {"jobs": ["sweep / sweep"], "events": ["schedule", "workflow_dispatch"], "lane": "ci-deploy-vm-02"}}},
  "example-org/mobile": {"id": 1007, "branch": "main", "workflows": {
    "submit.yml": {"jobs": ["submit / submit"], "events": ["workflow_dispatch"], "lane": "ci-deploy-vm-02"},
    "release.yml": {"jobs": ["release / detect", "release / guard", "release / deploy-ios"], "events": ["push", "workflow_dispatch"], "lane": "ci-deploy-vm-02"}}},
  "example-org/server": {"id": 1008, "branch": "main", "workflows": {
    "release.yml": {"jobs": ["release / detect", "release / guard"], "events": ["push", "workflow_dispatch"], "lane": "ci-deploy-vm-02"}}},
  "example-org/service": {"id": 1009, "branch": "main", "workflows": {
    "release.yml": {"jobs": ["release / detect", "release / guard"], "events": ["workflow_dispatch"], "lane": "ci-deploy-vm-02"}}},
  "example-org/app-three": {"id": 1010, "branch": "main", "workflows": {
    "auto-fix.yml": {"jobs": ["fix"], "events": ["issue_comment", "workflow_run"], "lane": "ci-deploy-vm-02"}}},
  "example-org/kit": {"id": 1011, "branch": "main", "workflows": {
    "auto-fix.yml": {"jobs": ["fix"], "events": ["issue_comment", "workflow_run"], "lane": "ci-deploy-vm-02"}}},
  "example-org/alt": {"id": 1013, "branch": "main", "workflows": {
    "rollout-consumers.yml": {"jobs": ["prepare"], "events": ["workflow_dispatch"], "lane": "ci-deploy-vm-02", "matrix": "^rollout|fan-out$"}}},
  "example-org/platform": {"id": 1012, "branch": "main", "workflows": {
    "rollout-consumers.yml": {"jobs": ["prepare"], "events": ["workflow_dispatch", "schedule"], "lane": "ci-deploy-vm-02",
      "matrix": "^rollout \\(example-org/[a-zA-Z0-9][a-zA-Z0-9._-]{0,99}\\)$"}}}
}`

func writePolicy(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "ci-deploy-policy.json")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// Exercise the CLI and GitHub wire shapes. A rejected release must produce no runnable claim.
func TestDeployDemandCLI(t *testing.T) {
	const tagRepo = "example-org/tag-lib"
	const fabricRepo = "example-org/fabric-lib"
	const branchRepo = "example-org/branch-lib"
	const source = "0123456789abcdef0123456789abcdef01234567"
	const annotated = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	const tip = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	for _, tc := range []struct {
		name, repo, change string
		want, unavailable  bool
	}{
		{"owner annotated tag on main", tagRepo, "", true, false},
		{"fabric publisher display name", fabricRepo, "", true, false},
		{"fabric job id is not its name", fabricRepo, "job-id", false, false},
		{"lightweight tag at tip", tagRepo, "lightweight", true, false},
		{"main manual dispatch", branchRepo, "", true, false},
		{"main pushed by existing merger", branchRepo, "main-push", true, false},
		{"nonowner manual dispatch", branchRepo, "actor", false, false},
		{"nonowner manual rerun", branchRepo, "rerun", false, false},
		{"direct tag publisher", tagRepo, "direct-tag", false, false},
		{"owner retries only the publisher", tagRepo, "publisher-retry", true, false},
		{"another actor retries publisher", tagRepo, "untrusted-publisher-retry", false, false},
		{"later failed preflight supersedes old success", tagRepo, "failed-later-preflight", false, false},
		{"different signal in rerun", tagRepo, "changed-retry-signal", false, false},
		{"missing preflight", tagRepo, "missing-preflight", false, false},
		{"failed preflight", tagRepo, "failed-preflight", false, false},
		{"ambiguous preflight", tagRepo, "duplicate-preflight", false, false},
		{"preflight workflow sha mismatch", tagRepo, "other-preflight-sha", false, false},
		{"wrong signal workflow", tagRepo, "signal-path", false, false},
		{"wrong signal attempt", tagRepo, "signal-attempt", false, false},
		{"wrong signal event", tagRepo, "signal-event", false, false},
		{"signal from another source repo", tagRepo, "signal-repo", false, false},
		{"failed source signal", tagRepo, "signal-failed", false, false},
		{"protected default workflow no longer on main", tagRepo, "workflow-off-main", false, false},
		{"pull request", tagRepo, "pr", false, false},
		{"other workflow", tagRepo, "path", false, false},
		{"other job", tagRepo, "job", false, false},
		{"other repository identity", tagRepo, "changed-id", false, true},
		{"fork run", tagRepo, "fork", false, false},
		{"other tag actor", tagRepo, "actor", false, false},
		{"other rerun actor", tagRepo, "rerun", false, false},
		{"moved tag", tagRepo, "moved", false, false},
		{"invalid annotated object", tagRepo, "peel", false, true},
		{"off default ancestry", tagRepo, "diverged", false, false},
		{"ambiguous branch and tag", tagRepo, "ambiguous", false, false},
		{"another git ref returned", tagRepo, "wrong-ref", false, true},
		{"stale job SHA", tagRepo, "stale-job", false, false},
		{"Box01 selector", tagRepo, "box01", false, false},
		{"extra selector", tagRepo, "extra-label", false, false},
		{"other manual ref", branchRepo, "branch", false, false},
		{"inconclusive GitHub read", tagRepo, "unreadable", false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			id := 1001
			event := "workflow_run"
			defaultBranch, jobName := "main", "publish"
			if tc.repo == fabricRepo {
				id = 1002
				defaultBranch, jobName = "release-line", "Verify and publish prerelease"
			}
			if tc.repo == branchRepo {
				id = 1003
				event = "workflow_dispatch"
			}
			who := map[string]any{"id": releaseOwner.ID, "login": releaseOwner.Login}
			metadata := map[string]any{"private": true, "visibility": "private", "full_name": tc.repo, "default_branch": defaultBranch, "id": id, "owner": who}
			v := map[string]any{"id": 51, "run_attempt": 1, "status": "queued", "event": event, "path": ".github/workflows/publish.yml", "head_branch": defaultBranch, "head_sha": tip, "repository": metadata, "head_repository": metadata, "actor": who, "triggering_actor": who}
			j := map[string]any{"id": 99, "run_id": 51, "run_attempt": 1, "name": jobName, "status": "queued", "head_branch": defaultBranch, "head_sha": tip, "runner_id": nil, "runner_name": nil, "labels": []string{"self-hosted", "ci-deploy-vm-02"}, "created_at": "2026-11-01T02:03:04Z"}
			signal := map[string]any{"id": 61, "run_attempt": 2, "status": "completed", "conclusion": "success", "event": "push", "path": ".github/workflows/release-tag.yml", "head_branch": "v1", "head_sha": source, "repository": metadata, "head_repository": metadata, "actor": who, "triggering_actor": who}
			preflight := map[string]any{"id": 98, "run_id": 51, "run_attempt": 1, "name": "Verify release signal 61.2", "status": "completed", "conclusion": "success", "head_branch": defaultBranch, "head_sha": tip}
			jobs := []any{j}
			if tc.repo != branchRepo && tc.change != "missing-preflight" {
				jobs = append(jobs, preflight)
			}
			actorSource := signal
			if tc.repo == branchRepo {
				actorSource = v
			}
			switch tc.change {
			case "publisher-retry", "untrusted-publisher-retry", "failed-later-preflight", "changed-retry-signal":
				v["run_attempt"], j["run_attempt"] = 3, 3
				jobs = []any{j}
				if tc.change == "untrusted-publisher-retry" {
					v["triggering_actor"] = map[string]any{"id": 2, "login": "other-user"}
				}
			case "main-push":
				v["event"], v["actor"] = "push", map[string]any{"id": 2, "login": "merger"}
			case "direct-tag":
				v["event"], v["head_branch"], j["head_branch"] = "push", "v1", "v1"
			case "failed-preflight":
				preflight["conclusion"] = "cancelled"
			case "duplicate-preflight":
				jobs = append(jobs, map[string]any{"id": 97, "run_id": 51, "run_attempt": 1, "name": "Verify release signal 62.2", "status": "completed", "conclusion": "success", "head_branch": defaultBranch, "head_sha": tip})
			case "other-preflight-sha":
				preflight["head_sha"] = annotated
			case "signal-path":
				signal["path"] = ".github/workflows/ci.yml"
			case "signal-attempt":
				signal["run_attempt"] = 3
			case "signal-event":
				signal["event"] = "pull_request"
			case "signal-repo":
				signal["head_repository"] = map[string]any{"id": 2}
			case "signal-failed":
				signal["conclusion"] = "failure"
			case "lightweight":
				signal["head_sha"] = tip
			case "workflow-off-main":
				v["head_sha"], j["head_sha"] = source, source
			case "pr":
				v["event"] = "pull_request_target"
			case "path":
				v["path"] = ".github/workflows/ci.yml"
			case "job":
				j["name"] = "verify"
			case "job-id":
				j["name"] = "publish"
			case "changed-id":
				metadata["id"] = 2
			case "fork":
				v["head_repository"] = map[string]any{"id": 2, "full_name": tc.repo, "private": true, "owner": who}
			case "actor":
				actorSource["actor"] = map[string]any{"id": 2, "login": "other-user"}
			case "rerun":
				actorSource["triggering_actor"] = map[string]any{"id": 2, "login": "other-user"}
			case "stale-job":
				j["head_sha"] = annotated
			case "box01":
				j["labels"] = []string{"self-hosted", "ci-fresh-vm"}
			case "extra-label":
				j["labels"] = []string{"self-hosted", "ci-deploy-vm-02", "ci"}
			case "branch":
				v["head_branch"] = "test"
				j["head_branch"] = "test"
			}
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "GET" || r.Host != "api.github.com" || r.Header.Get("Authorization") != "Bearer "+testPAT {
					t.Error("request crossed read-only GitHub boundary")
					w.WriteHeader(403)
					return
				}
				route := strings.TrimPrefix(r.URL.Path, "/repos/"+tc.repo)
				send := func(o any) { json.NewEncoder(w).Encode(o) }
				object := func(kind, sha string) map[string]string { return map[string]string{"type": kind, "sha": sha} }
				switch route {
				case "":
					send(metadata)
				case "/actions/runs":
					rows := []any{}
					if r.URL.Query().Get("status") == "queued" {
						rows = append(rows, v)
					}
					send(map[string]any{"total_count": len(rows), "workflow_runs": rows})
				case "/actions/runs/51/jobs":
					if r.URL.Query().Get("filter") != "all" {
						t.Error("rerun lookup did not include retained job outputs")
					}
					history := []any{preflight, j}
					if tc.change == "failed-later-preflight" || tc.change == "changed-retry-signal" {
						later := map[string]any{"id": 100, "run_id": 51, "run_attempt": 2, "name": preflight["name"], "status": "completed", "conclusion": "failure", "head_branch": defaultBranch, "head_sha": tip}
						if tc.change == "changed-retry-signal" {
							later["name"], later["conclusion"] = "Verify release signal 62.2", "success"
						}
						history = append(history, later)
					}
					send(map[string]any{"total_count": len(history), "jobs": history})
				case "/actions/runs/51/attempts/1/jobs", "/actions/runs/51/attempts/3/jobs":
					send(map[string]any{"total_count": len(jobs), "jobs": jobs})
				case "/actions/runs/61/attempts/2":
					send(signal)
				case "/git/matching-refs/heads/v1", "/git/matching-refs/tags/" + defaultBranch:
					rows := []any{}
					if tc.change == "ambiguous" && strings.Contains(route, "/heads/") {
						rows = append(rows, map[string]string{"ref": "refs/heads/v1"})
					}
					send(rows)
				case "/git/ref/tags/v1":
					if tc.change == "unreadable" {
						w.WriteHeader(404)
						return
					}
					ref := "refs/tags/v1"
					if tc.change == "wrong-ref" {
						ref = "refs/heads/v1"
					}
					obj := object("tag", annotated)
					if tc.change == "lightweight" {
						obj = object("commit", tip)
					}
					send(map[string]any{"ref": ref, "object": obj})
				case "/git/tags/" + annotated:
					target := source
					if tc.change == "moved" {
						target = tip
					}
					id := annotated
					if tc.change == "peel" {
						id = source
					}
					send(map[string]any{"sha": id, "object": object("commit", target)})
				case "/git/ref/heads/" + defaultBranch:
					send(map[string]any{"ref": "refs/heads/" + defaultBranch, "object": object("commit", tip)})
				case "/compare/" + source + "..." + tip:
					status, merge := "ahead", source
					if tc.change == "diverged" || tc.change == "workflow-off-main" {
						status, merge = "diverged", tip
					}
					send(map[string]any{"status": status, "base_commit": map[string]string{"sha": source}, "merge_base_commit": map[string]string{"sha": merge}})
				default:
					t.Errorf("unexpected API path %s", route)
					w.WriteHeader(404)
				}
			}))
			defer server.Close()
			f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://"), policy: writePolicy(t, testPolicy)}
			cmd := f.command("deploy-demand", tc.repo)
			cmd.Stdin = strings.NewReader(testPAT)
			raw, err := cmd.Output()
			if (err != nil) != tc.unavailable {
				t.Fatalf("unexpected CLI exit %v: %s", err, raw)
			}
			var out struct {
				Jobs        []queuedJob
				Unavailable map[string]string
			}
			if err := json.Unmarshal(raw, &out); err != nil {
				t.Fatal(err)
			}
			if len(out.Jobs) > 1 || (len(out.Jobs) == 1) != tc.want || (out.Unavailable[tc.repo] != "") != tc.unavailable {
				t.Fatalf("unexpected claim or availability: %s", raw)
			}
			if tc.want && (out.Jobs[0].JobID != 99 || out.Jobs[0].RunnerLabel != "ci-deploy-vm-02") {
				t.Fatalf("misrouted claim %s", raw)
			}
		})
	}
}

// Use the job display names Actions returns for reusable workflows and matrix jobs.
func TestAsyncDeployDemandCLI(t *testing.T) {
	const tip = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	for _, tc := range []struct {
		repo                     string
		id                       int64
		file, event, branch, job string
		want                     bool
	}{
		{"site", 1004, "deploy.yml", "push", "main", "deploy", true},
		{"site", 1004, "deploy.yml", "pull_request", "main", "deploy", false},
		{"app-one", 1006, "auto-fix.yml", "issue_comment", "main", "fix", true},
		{"app-one", 1006, "bug-sweep.yml", "schedule", "main", "sweep / sweep", true},
		{"app-two", 1005, "release.yml", "push", "main", "trigger-onprem", true},
		{"mobile", 1007, "submit.yml", "workflow_dispatch", "main", "submit / submit", true},
		{"mobile", 1007, "release.yml", "push", "main", "release / deploy-ios", true},
		{"server", 1008, "release.yml", "push", "main", "release / detect", true},
		{"service", 1009, "release.yml", "workflow_dispatch", "main", "release / guard", true},
		{"app-three", 1010, "auto-fix.yml", "workflow_run", "main", "fix", true},
		{"kit", 1011, "auto-fix.yml", "workflow_run", "main", "fix", true},
		{"alt", 1013, "rollout-consumers.yml", "workflow_dispatch", "main", "rollout", true},
		{"alt", 1013, "rollout-consumers.yml", "workflow_dispatch", "main", "fan-out", true},
		{"alt", 1013, "rollout-consumers.yml", "workflow_dispatch", "main", "x-fan-out", false},
		{"alt", 1013, "rollout-consumers.yml", "workflow_dispatch", "main", "rollout-extra", false},
		{"platform", 1012, "rollout-consumers.yml", "push", "main", "prepare", false},
		{"platform", 1012, "rollout-consumers.yml", "workflow_dispatch", "main", "prepare", true},
		{"platform", 1012, "rollout-consumers.yml", "workflow_dispatch", "main", "rollout (example-org/mobile)", true},
		{"platform", 1012, "rollout-consumers.yml", "workflow_dispatch", "main", "rollout (other/repo)", false},
		{"platform", 1012, "rollout-consumers.yml", "schedule", "main", "prepare", true},
		{"platform", 1012, "rollout-consumers.yml", "schedule", "main", "rollout (example-org/x)", true},
		{"platform", 1012, "rollout-consumers.yml", "schedule", "main", "canary", false},
		{"platform", 1012, "rollout-consumers.yml", "schedule", "other", "prepare", false},
		{"platform", 1012, "rollout-consumers.yml", "pull_request", "main", "prepare", false},
		{"platform", 1012, "ci-box-probe.yml", "schedule", "main", "prepare", false},
		{"platform", 1012, "ci-box-probe.yml", "workflow_dispatch", "main", "docker", false},
		{"app-one", 1006, "auto-fix.yml", "pull_request", "main", "fix", false},
		{"app-one", 1006, "auto-fix.yml", "workflow_run", "other", "fix", false},
		{"server", 1008, "release.yml", "push", "main", "release / deploy-onprem", false},
		{"kit", 1011, "bug-sweep.yml", "schedule", "main", "sweep / sweep", false},
	} {
		t.Run(strings.Join([]string{tc.repo, tc.file, tc.event, tc.branch, tc.job}, "-"), func(t *testing.T) {
			repo := "example-org/" + tc.repo
			meta := map[string]any{"id": tc.id, "full_name": repo, "private": true, "visibility": "private", "default_branch": "main", "owner": releaseOwner}
			runData := map[string]any{"id": 51, "run_attempt": 1, "status": "queued", "event": tc.event, "path": ".github/workflows/" + tc.file, "head_sha": tip, "head_branch": tc.branch, "repository": meta, "head_repository": meta, "actor": releaseOwner, "triggering_actor": releaseOwner}
			jobData := map[string]any{"id": 99, "run_id": 51, "run_attempt": 1, "status": "queued", "name": tc.job, "head_sha": tip, "head_branch": tc.branch, "labels": []string{"self-hosted", "ci-deploy-vm-02"}, "runner_id": nil, "runner_name": nil, "created_at": "2026-11-01T02:03:04Z"}
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "GET" || r.Host != "api.github.com" || !strings.HasPrefix(r.URL.Path, "/repos/"+repo) {
					t.Errorf("unexpected API request %s %s", r.Method, r.URL.Path)
					http.NotFound(w, r)
					return
				}
				var response any
				switch strings.TrimPrefix(r.URL.Path, "/repos/"+repo) {
				case "":
					response = meta
				case "/actions/runs":
					runs := []any{}
					status := "queued"
					if tc.repo == "site" { // Reproduce the missing status index for a landing deploy.
						status = ""
					}
					if r.URL.Query().Get("status") == status {
						runs = append(runs, runData)
					}
					response = map[string]any{"total_count": len(runs), "workflow_runs": runs}
				case "/actions/runs/51/attempts/1/jobs":
					response = map[string]any{"total_count": 1, "jobs": []any{jobData}}
				case "/git/matching-refs/tags/main":
					response = []any{}
				case "/git/ref/heads/main":
					response = map[string]any{"ref": "refs/heads/main", "object": map[string]any{"type": "commit", "sha": tip}}
				default:
					t.Errorf("unexpected API path %s", r.URL.Path)
					http.NotFound(w, r)
					return
				}
				json.NewEncoder(w).Encode(response)
			}))
			defer server.Close()
			f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://"), policy: writePolicy(t, testPolicy)}
			cmd := f.command("deploy-demand", "--empty-run-etags", repo)
			body, err := json.Marshal(map[string]any{"token": testPAT, "empty_run_etags": map[string]any{}})
			if err != nil {
				t.Fatal(err)
			}
			cmd.Stdin = strings.NewReader(string(body))
			data, err := cmd.Output()
			var out struct {
				Jobs        []queuedJob
				Unavailable map[string]string
			}
			if err != nil || json.Unmarshal(data, &out) != nil || len(out.Unavailable) != 0 {
				t.Fatalf("unexpected demand failure %v: %s", err, data)
			}
			// Deploy rows never carry the review lane's rollout marker.
			if (len(out.Jobs) == 1) != tc.want || len(out.Jobs) > 1 || (tc.want && (out.Jobs[0].JobID != 99 || out.Jobs[0].RunnerLabel != "ci-deploy-vm-02" || out.Jobs[0].Rollout)) {
				t.Fatalf("unexpected job admission: %s", data)
			}
		})
	}
}

// A policy the worker cannot fully trust approves nothing and never reaches GitHub.
func TestDeployPolicyRefusals(t *testing.T) {
	const valid = `{"jobs": ["fix"], "events": ["workflow_run"], "lane": "ci-deploy-vm-02"}`
	entry := func(workflow string) string {
		return `"example-org/app-one": {"id": 1, "branch": "main", "workflows": {"auto-fix.yml": ` + workflow + `}}`
	}
	file := func(workflow string) string { return "{" + entry(workflow) + "}" }
	withWorkflow := func(extra string) string { return file(strings.Replace(valid, "}", extra+"}", 1)) }
	for _, tc := range []struct{ name, policy string }{
		{"missing file", ""},
		{"malformed JSON", `{`},
		{"trailing data", file(valid) + ` {}`},
		{"empty policy", `{}`},
		{"unknown key", withWorkflow(`, "extra": 1`)},
		{"unknown entry key", strings.Replace(file(valid), `"branch"`, `"extra": 1, "branch"`, 1)},
		{"duplicate repo", "{" + entry(valid) + "," + entry(valid) + "}"},
		{"duplicate workflow key", file(`{"jobs": ["fix"], "jobs": ["fix"], "events": ["workflow_run"], "lane": "ci-deploy-vm-02"}`)},
		{"zero id", strings.Replace(file(valid), `"id": 1`, `"id": 0`, 1)},
		{"negative id", strings.Replace(file(valid), `"id": 1`, `"id": -5`, 1)},
		{"empty branch", strings.Replace(file(valid), `"main"`, `""`, 1)},
		{"empty jobs", file(strings.Replace(valid, `["fix"]`, `[]`, 1))},
		{"empty job name", file(strings.Replace(valid, `["fix"]`, `[""]`, 1))},
		{"empty events", file(strings.Replace(valid, `["workflow_run"]`, `[]`, 1))},
		{"missing lane", file(`{"jobs": ["fix"], "events": ["workflow_run"]}`)},
		{"other lane", strings.Replace(file(valid), `ci-deploy-vm-02`, `ci-fresh-vm`, 1)},
		{"invalid matrix regex", withWorkflow(`, "matrix": "^rollout (["`)},
		{"empty matrix", withWorkflow(`, "matrix": ""`)},
		{"case-variant workflow key", withWorkflow(`, "OwnerDispatch": true`)},
		{"case-variant entry key", strings.Replace(file(valid), `"id"`, `"ID"`, 1)},
		{"null ownerDispatch", withWorkflow(`, "ownerDispatch": null`)},
		{"null tagSignal", withWorkflow(`, "tagSignal": null`)},
		{"null matrix", withWorkflow(`, "matrix": null`)},
		{"null lane", file(strings.Replace(valid, `"ci-deploy-vm-02"`, `null`, 1))},
		{"null jobs", file(strings.Replace(valid, `["fix"]`, `null`, 1))},
		{"null events", file(strings.Replace(valid, `["workflow_run"]`, `null`, 1))},
		{"null id", strings.Replace(file(valid), `"id": 1`, `"id": null`, 1)},
		{"null branch", strings.Replace(file(valid), `"main"`, `null`, 1)},
		{"null workflows", `{"example-org/app-one": {"id": 1, "branch": "main", "workflows": null}}`},
		{"matrix escaping its wrapper", withWorkflow(`, "matrix": "rollout)|(?:fan-out"`)},
		{"workflow path instead of file name", strings.Replace(file(valid), `"auto-fix.yml"`, `".github/workflows/auto-fix.yml"`, 1)},
		{"workflow backslash path", strings.Replace(file(valid), `"auto-fix.yml"`, `"..\\auto-fix.yml"`, 1)},
		{"empty workflow name", strings.Replace(file(valid), `"auto-fix.yml"`, `""`, 1)},
		{"non-boolean flag", withWorkflow(`, "tagSignal": "yes"`)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				t.Errorf("refused policy reached GitHub: %s", r.URL.Path)
				http.NotFound(w, r)
			}))
			defer server.Close()
			f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://"), policy: filepath.Join(t.TempDir(), "absent.json")}
			if tc.policy != "" {
				f.policy = writePolicy(t, tc.policy)
			}
			cmd := f.command("deploy-demand", "example-org/app-one")
			cmd.Stdin = strings.NewReader(testPAT)
			var stdout, stderr strings.Builder
			cmd.Stdout, cmd.Stderr = &stdout, &stderr
			if err := cmd.Run(); err == nil || stdout.String() != "" || strings.TrimSpace(stderr.String()) != "invalid_deploy_policy" {
				t.Fatalf("policy was not refused: %v stdout=%q stderr=%q", err, stdout.String(), stderr.String())
			}
		})
	}

	// The valid baseline is accepted, so the refusals above are not an artefact of the fixture.
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		http.NotFound(w, r)
	}))
	defer server.Close()
	f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://"), policy: writePolicy(t, file(valid))}
	cmd := f.command("deploy-demand", "example-org/app-one")
	cmd.Stdin = strings.NewReader(testPAT)
	if out, _ := cmd.CombinedOutput(); requests.Load() == 0 || strings.Contains(string(out), "invalid_deploy_policy") {
		t.Fatalf("valid policy was refused or ignored: %s", out)
	}
	// A repository outside the policy is refused before any lookup.
	cmd = f.command("deploy-demand", "example-org/unlisted")
	cmd.Stdin = strings.NewReader(testPAT)
	before := requests.Load()
	if out, err := cmd.CombinedOutput(); err == nil || strings.TrimSpace(string(out)) != "invalid_deploy_roster" || requests.Load() != before {
		t.Fatalf("unlisted repository was not refused: %v %s", err, out)
	}
}
