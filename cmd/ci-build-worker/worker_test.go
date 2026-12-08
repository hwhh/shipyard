package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const testPAT = "synthetic-host-pat"

type fixtureTransport string

func (host fixtureTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	proxy := r.Clone(r.Context())
	proxy.Host = r.URL.Host
	proxy.URL.Host, proxy.URL.Scheme = string(host), "http"
	return http.DefaultTransport.RoundTrip(proxy)
}

func TestCLIProcess(t *testing.T) {
	host := os.Getenv("WORKER_TEST_SERVICE")
	if host == "" {
		t.Skip("subprocess entry")
	}
	os.Exit(cli(runtime{fixtureTransport(host), os.Getenv("WORKER_TEST_POLICY")}, os.Args[3:], os.Stdout, os.Stderr))
}

type fixture struct {
	*testing.T
	host, policy string
}

func (f fixture) must(err error) {
	f.Helper()
	if err != nil {
		f.Fatal(err)
	}
}

func (f fixture) command(args ...string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], append([]string{"-test.run=^TestCLIProcess$", "--"}, args...)...)
	cmd.Env = []string{"WORKER_TEST_SERVICE=" + f.host, "WORKER_TEST_POLICY=" + f.policy}
	return cmd
}

func (f fixture) noCredential(data []byte) {
	f.Helper()
	if bytes.Contains(data, []byte(testPAT)) {
		f.Fatal("credential marker escaped its boundary")
	}
}

func TestRetiredSlotCommands(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		t.Error("retired command contacted GitHub")
	}))
	defer server.Close()
	f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://")}
	for _, args := range [][]string{{"serve", "slot"}, {"status", "slot"}, {"withdraw", "slot", "owner/repo"}, {"reconcile", "slot", "owner/repo"}} {
		cmd := f.command(args...)
		output, err := cmd.CombinedOutput()
		if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != 1 || strings.TrimSpace(string(output)) != "invalid_command" {
			t.Fatalf("%v was not rejected at command dispatch: %v, %s", args, err, output)
		}
	}
}

func TestReviewDemandCLI(t *testing.T) {
	const a, b = "hwhh/First", "Hwhh/Second"
	const missing, public, unstable = "hwhh/missing", "hwhh/public", "hwhh/unstable"
	const empty, limited, unqueried = "hwhh/empty", "hwhh/limited", "hwhh/unqueried"
	const secondary, malformed = "hwhh/secondary", "hwhh/malformed"
	const instant = "2026-11-01T01:02:03Z"
	var requests atomic.Int32
	reset := time.Now().UTC().Truncate(time.Second).Add(4 * time.Minute)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.Host != "api.github.com" || r.Method != http.MethodGet || r.Header.Get("Authorization") != "Bearer "+testPAT {
			t.Error("request crossed the read-only Actions boundary")
			w.WriteHeader(401)
			return
		}
		ownerRepo, path, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/repos/"), "/actions/")
		send := func(v any) { json.NewEncoder(w).Encode(v) }
		if ownerRepo == unqueried {
			t.Error("request issued after rate limit")
		}
		if ownerRepo == missing {
			http.Error(w, testPAT, 404) // Untrusted response data must stay off stdout and stderr.
			return
		}
		if path == "" {
			send(map[string]any{"private": ownerRepo != public, "visibility": "private", "full_name": strings.ToLower(ownerRepo)})
			return
		}
		if ownerRepo == secondary {
			w.WriteHeader(403)
			send(map[string]string{"message": "You have exceeded a secondary rate limit."})
			return
		}
		if ownerRepo == malformed {
			io.WriteString(w, `{"total_count":0,"workflow_runs":[]}invalid`)
			return
		}
		if ownerRepo == "hwhh/later" {
			w.Header().Set("Retry-After", reset.Format(http.TimeFormat))
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		if ownerRepo == limited {
			w.Header().Set("X-RateLimit-Remaining", "0")
			w.Header().Set("X-RateLimit-Reset", fmt.Sprint(reset.Unix()))
			w.Header().Set("Retry-After", "120")
			w.WriteHeader(403)
			return
		}
		run := 22
		if ownerRepo == b {
			run = 23
		}
		if path == "runs" {
			status := r.URL.Query().Get("status")
			if ownerRepo == unstable && status == "pending" {
				send(map[string]any{"total_count": 1, "workflow_runs": []any{}})
				return
			}
			rows := []any{}
			if status == "in_progress" && ownerRepo != empty {
				rows = append(rows, map[string]any{"id": run, "run_attempt": 2, "status": status})
			}
			send(map[string]any{"total_count": len(rows), "workflow_runs": rows})
			return
		}
		if path != fmt.Sprintf("runs/%d/attempts/2/jobs", run) {
			t.Errorf("unexpected listing path %s", path)
			w.WriteHeader(404)
			return
		}
		makeJob := func(id int, created string, runner any, labels ...string) map[string]any {
			return map[string]any{"id": id, "run_id": run, "status": "queued", "created_at": created,
				"runner_id": runner, "runner_name": nil, "labels": labels}
		}
		if ownerRepo == b {
			send(map[string]any{"total_count": 1, "jobs": []any{makeJob(31, instant, nil, "CI-FRESH", "Self-Hosted")}})
			return
		}
		rows := []any{
			makeJob(90, instant, 44, "self-hosted", "ci-fresh"),
			makeJob(91, instant, nil, "self-hosted", "ci-fresh", "extra"),
			makeJob(92, instant, nil, "ci-fresh"),
			makeJob(93, instant, nil, "ci-fresh", "ci-fresh"),
			makeJob(94, instant, nil, "ſelf-hosted", "ci-fresh"),
			makeJob(32, instant, nil, "self-hosted", "ci-fresh"),
			makeJob(34, instant, nil, "Ci-Fresh-VM", "Self-Hosted"),
			makeJob(95, instant, 44, "self-hosted", "ci-fresh-vm"),
			makeJob(96, instant, nil, "self-hosted", "ci-fresh-vm", "extra"),
			makeJob(97, instant, nil, "ci-fresh", "ci-fresh-vm"),
			makeJob(98, instant, nil, "self-hosted", "other-vm"),
		}
		if r.URL.Query().Get("page") == "2" {
			rows = []any{makeJob(33, "2026-11-01T00:00:00Z", nil, "self-hosted", "ci-fresh")}
		}
		send(map[string]any{"total_count": 12, "jobs": rows})
	}))
	t.Cleanup(server.Close)
	f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://")}
	call := func(code int, token string, repos ...string) string {
		t.Helper()
		cmd := f.command(append([]string{"review-demand"}, repos...)...)
		cmd.Stdin = strings.NewReader(token)
		var diagnostics bytes.Buffer
		cmd.Stderr = &diagnostics
		out, err := cmd.Output()
		f.noCredential(out)
		f.noCredential(diagnostics.Bytes())
		if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != code {
			t.Fatalf("review-demand returned %v (%s)", err, diagnostics.Bytes())
		}
		return string(out)
	}
	assertJSON := func(got, want string) {
		t.Helper()
		var actual, expected any
		f.must(json.Unmarshal([]byte(got), &actual))
		f.must(json.Unmarshal([]byte(want), &expected))
		if !reflect.DeepEqual(actual, expected) {
			t.Fatalf("got %s, want %s", got, want)
		}
	}
	assertJSON(call(0, testPAT+"\n", a, missing, public, unstable, malformed, b), `{
		"jobs":[
			{"repository":"hwhh/First","run_id":22,"job_id":33,"attempt":2,"created_at":"2026-11-01T00:00:00Z"},
			{"repository":"Hwhh/Second","run_id":23,"job_id":31,"attempt":2,"created_at":"2026-11-01T01:02:03Z"},
			{"repository":"hwhh/First","run_id":22,"job_id":32,"attempt":2,"created_at":"2026-11-01T01:02:03Z"},
			{"repository":"hwhh/First","run_id":22,"job_id":34,"attempt":2,"created_at":"2026-11-01T01:02:03Z","runner_label":"ci-fresh-vm"}
		],"unavailable":{"hwhh/missing":"actions_lookup_failed","hwhh/public":"private_repository_unverified","hwhh/unstable":"actions_listing_incomplete","hwhh/malformed":"actions_response_invalid"}}`)
	assertJSON(call(0, testPAT, empty), `{"jobs":[],"unavailable":{}}`)
	assertJSON(call(1, testPAT, missing), `{"jobs":[],"unavailable":{"hwhh/missing":"actions_lookup_failed"}}`)
	assertJSON(call(0, testPAT, b, limited, unqueried), fmt.Sprintf(`{
		"jobs":[{"repository":"Hwhh/Second","run_id":23,"job_id":31,"attempt":2,"created_at":"2026-11-01T01:02:03Z"}],
		"unavailable":{"hwhh/limited":"actions_rate_limited","hwhh/unqueried":"actions_rate_limited"},"retry_at":%q}`, reset.Format(time.RFC3339)))

	start := time.Now()
	type backoffResponse struct {
		RetryAt     time.Time         `json:"retry_at"`
		Unavailable map[string]string `json:"unavailable"`
	}
	var absolute, headerless backoffResponse
	f.must(json.Unmarshal([]byte(call(1, testPAT, "hwhh/later", unqueried)), &absolute))
	if !absolute.RetryAt.Equal(reset) {
		t.Fatal("shortened an absolute demand retry deadline")
	}
	f.must(json.Unmarshal([]byte(call(1, testPAT, secondary, unqueried)), &headerless))
	if headerless.RetryAt.Before(start.Add(time.Minute)) || headerless.Unavailable[unqueried] != "actions_rate_limited" {
		t.Fatal("headerless secondary rate limit did not suspend the scan")
	}

	before := requests.Load()
	for _, repos := range [][]string{nil, {a, "hwhh/FIRST"}, {a, "other/repo"}, {a, "hwhh/../bad"}, {a, "hwhh/Kelvin"}, make([]string, 65)} {
		if call(1, testPAT, repos...) != "" {
			t.Fatal("invalid roster produced a demand snapshot")
		}
	}
	for _, token := range []string{"", testPAT + "\ninvalid", strings.Repeat("x", 8192)} {
		if call(1, token, a) != "" {
			t.Fatal("invalid bearer produced a demand snapshot")
		}
	}
	if requests.Load() != before {
		t.Fatal("invalid input reached GitHub")
	}
}

func TestReviewDemandConditional(t *testing.T) {
	const repo = "hwhh/conditional"
	const etag = `W/"empty-page"`
	var phase atomic.Value
	var unchanged, privateReads, jobReads atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mode := phase.Load().(string)
		if r.Host != "api.github.com" || r.Method != http.MethodGet || r.Header.Get("Authorization") != "Bearer "+testPAT {
			t.Error("conditional scan lost authenticated read boundary")
		}
		path := strings.TrimPrefix(r.URL.Path, "/repos/"+repo)
		conditional := r.Header.Get("If-None-Match")
		if path != "/actions/runs" && conditional != "" {
			t.Error("unexpected conditional metadata or job request")
		}
		switch path {
		case "":
			privateReads.Add(1)
			fmt.Fprintf(w, `{"private":true,"visibility":"private","full_name":%q}`, repo)
		case "/actions/runs":
			if r.URL.Query().Get("page") != "1" {
				t.Error("unexpected page")
			}
			if r.URL.Query().Get("status") == "queued" {
				switch mode {
				case "forbidden":
					w.WriteHeader(403)
					return
				case "not-found":
					w.WriteHeader(404)
					return
				case "limited":
					w.WriteHeader(429)
					return
				case "invalid":
					io.WriteString(w, `{"total_count":1,"workflow_runs":[]}`)
					return
				case "unrequested":
					w.Header().Set("ETag", etag)
					w.WriteHeader(304)
					return
				case "mismatched":
					w.Header().Set("ETag", `"different"`)
					w.WriteHeader(304)
					return
				case "active", "assigned":
					if mode == "active" && conditional != etag {
						t.Error("changed list was not revalidated")
					}
					if mode == "assigned" && conditional != "" {
						t.Error("nonempty list validator was reused")
					}
					w.Header().Set("ETag", `"nonempty"`)
					io.WriteString(w, `{"total_count":1,"workflow_runs":[{"id":10,"run_attempt":2,"status":"queued"}]}`)
					return
				}
			}
			stored, revalidated := etag, strings.TrimPrefix(etag, "W/")
			if r.URL.Query().Get("status") == "waiting" {
				stored, revalidated = revalidated, stored
			}
			w.Header().Set("ETag", stored)
			if conditional == stored {
				w.Header().Set("ETag", revalidated)
				unchanged.Add(1)
				w.WriteHeader(304)
				return
			}
			io.WriteString(w, `{"total_count":0,"workflow_runs":[]}`)
		case "/actions/runs/10/attempts/2/jobs":
			jobReads.Add(1)
			id := 0
			if mode == "assigned" {
				id = 123
			}
			fmt.Fprintf(w, `{"total_count":1,"jobs":[{"id":20,"run_id":10,"run_attempt":2,"status":"queued","runner_id":%d,"runner_name":null,"created_at":"2026-11-29T01:00:00Z","labels":["self-hosted","ci-fresh-vm"]}]}`, id)
		default:
			t.Errorf("unexpected request %s", path)
			w.WriteHeader(404)
		}
	}))
	t.Cleanup(server.Close)
	f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://")}
	var tags map[string]map[string]string
	call := func(mode string, code int, reason string, jobs int) {
		t.Helper()
		phase.Store(mode)
		input, err := json.Marshal(map[string]any{"token": testPAT, "empty_run_etags": tags})
		f.must(err)
		cmd := f.command("review-demand", "--empty-run-etags", repo)
		cmd.Stdin = bytes.NewReader(input)
		out, err := cmd.Output()
		if cmd.ProcessState == nil || cmd.ProcessState.ExitCode() != code {
			t.Fatalf("%s: %v", mode, err)
		}
		f.noCredential(out)
		var report struct {
			Jobs        []queuedJob
			Unavailable map[string]string
			Tags        map[string]map[string]string `json:"empty_run_etags"`
		}
		f.must(json.Unmarshal(out, &report))
		if len(report.Jobs) != jobs || report.Unavailable[repo] != reason {
			t.Fatalf("%s: unexpected result %s", mode, out)
		}
		if jobs == 1 && (report.Jobs[0].JobID != 20 || report.Jobs[0].Attempt != 2 || report.Jobs[0].RunnerLabel != "ci-fresh-vm") {
			t.Fatal("lost VM class or job identity")
		}
		if code != 0 && len(report.Tags) != 0 {
			t.Fatalf("%s: returned validators from a failed read", mode)
		}
		tags = report.Tags
	}
	call("empty", 0, "", 0)
	if len(tags[repo]) != 5 {
		t.Fatal("did not retain exactly the five empty validators")
	}
	call("empty", 0, "", 0)
	if unchanged.Load() != 5 {
		t.Fatal("unchanged empty lists were not revalidated")
	}
	if tags[repo]["queued"] != etag || tags[repo]["waiting"] != strings.TrimPrefix(etag, "W/") {
		t.Fatal("revalidation replaced the stored validators")
	}
	good := tags
	call("active", 0, "", 1)
	if len(tags[repo]) != 4 {
		t.Fatal("validator retained for a nonempty list")
	}
	call("assigned", 0, "", 0)
	if jobReads.Load() != 2 || privateReads.Load() != 4 {
		t.Fatal("missed changed job or private repository check")
	}
	for _, bad := range []struct{ mode, reason string }{
		{"forbidden", "actions_lookup_failed"}, {"not-found", "actions_lookup_failed"}, {"limited", "actions_rate_limited"},
		{"invalid", "actions_listing_incomplete"}, {"mismatched", "actions_lookup_failed"}, {"unrequested", "actions_lookup_failed"},
	} {
		tags = good
		if bad.mode == "unrequested" {
			tags = nil
		}
		call(bad.mode, 1, bad.reason, 0)
	}
}

func TestReviewDemandRolloutMarker(t *testing.T) {
	const repo = "hwhh/First"
	var branch atomic.Pointer[any]
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, path, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/repos/"), "/actions/")
		switch {
		case path == "":
			fmt.Fprint(w, `{"private":true,"visibility":"private","full_name":"hwhh/first"}`)
		case path == "runs" && r.URL.Query().Get("status") == "queued":
			run := map[string]any{"id": 22, "run_attempt": 1, "status": "queued"}
			if b := branch.Load(); b != nil {
				run["head_branch"] = *b
			}
			json.NewEncoder(w).Encode(map[string]any{"total_count": 1, "workflow_runs": []any{run}})
		case path == "runs":
			fmt.Fprint(w, `{"total_count":0,"workflow_runs":[]}`)
		case path == "runs/22/attempts/1/jobs":
			fmt.Fprint(w, `{"total_count":1,"jobs":[{"id":31,"run_id":22,"status":"queued","created_at":"2026-11-01T01:02:03Z","runner_id":null,"runner_name":null,"labels":["self-hosted","ci-fresh"]}]}`)
		default:
			t.Errorf("unexpected request %s", path)
			w.WriteHeader(404)
		}
	}))
	t.Cleanup(server.Close)
	f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://")}
	call := func(mode string, b any) (int, string) {
		t.Helper()
		branch.Store(&b)
		cmd := f.command(mode, repo)
		cmd.Stdin = strings.NewReader(testPAT)
		out, _ := cmd.Output()
		return cmd.ProcessState.ExitCode(), string(out)
	}
	const plain = `{"jobs":[{"repository":"hwhh/First","run_id":22,"job_id":31,"attempt":1,"created_at":"2026-11-01T01:02:03Z"}],"unavailable":{}}` + "\n"
	for _, tc := range []struct {
		branch any
		want   string
	}{
		{"ci/shipyard-rollout", strings.Replace(plain, `"created_at":"2026-11-01T01:02:03Z"`, `"created_at":"2026-11-01T01:02:03Z","rollout":true`, 1)},
		{"", plain},
		{"main", plain},
		{"CI/Shipyard-Rollout", plain},
		{"refs/heads/ci/shipyard-rollout", plain},
		{"ci/shipyard-rollout-x", plain},
		{strings.Repeat("a", 64<<10), plain},
	} {
		if code, out := call("review-demand", tc.branch); code != 0 || out != tc.want {
			t.Errorf("branch %.40q: exit %d, got %s", tc.branch, code, out)
		}
	}
	if code, out := call("review-demand", 7); code != 1 || strings.Contains(out, `"job_id"`) {
		t.Errorf("non-string head_branch: exit %d, got %s", code, out)
	}
}

func TestReviewDemandConcurrentStatusesAndRuns(t *testing.T) {
	const repo = "hwhh/parallel"
	var inFlight, maxStatuses, inFlightJobs, maxJobs atomic.Int32
	var slowStatus atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path := strings.TrimPrefix(r.URL.Path, "/repos/"+repo)
		switch path {
		case "":
			fmt.Fprintf(w, `{"private":true,"visibility":"private","full_name":%q}`, repo)
		case "/actions/runs":
			cur := inFlight.Add(1)
			for {
				prev := maxStatuses.Load()
				if cur <= prev || maxStatuses.CompareAndSwap(prev, cur) {
					break
				}
			}
			defer inFlight.Add(-1)
			status := r.URL.Query().Get("status")
			if slowStatus.Load() && status == "in_progress" {
				time.Sleep(150 * time.Millisecond)
			} else if slowStatus.Load() && status == "pending" {
				io.WriteString(w, `{"total_count":1,"workflow_runs":[]}`)
				return
			} else {
				time.Sleep(40 * time.Millisecond)
			}
			if status == "in_progress" {
				io.WriteString(w, `{"total_count":2,"workflow_runs":[{"id":10,"run_attempt":1,"status":"in_progress"},{"id":11,"run_attempt":1,"status":"in_progress"}]}`)
				return
			}
			io.WriteString(w, `{"total_count":0,"workflow_runs":[]}`)
		case "/actions/runs/10/attempts/1/jobs", "/actions/runs/11/attempts/1/jobs":
			cur := inFlightJobs.Add(1)
			for {
				prev := maxJobs.Load()
				if cur <= prev || maxJobs.CompareAndSwap(prev, cur) {
					break
				}
			}
			defer inFlightJobs.Add(-1)
			time.Sleep(40 * time.Millisecond)
			if strings.Contains(path, "/10/") {
				io.WriteString(w, `{"total_count":1,"jobs":[{"id":102,"run_id":10,"status":"queued","created_at":"2026-11-01T00:00:02Z","runner_id":null,"runner_name":null,"labels":["self-hosted","ci-fresh"]}]}`)
			} else {
				io.WriteString(w, `{"total_count":1,"jobs":[{"id":101,"run_id":11,"status":"queued","created_at":"2026-11-01T00:00:01Z","runner_id":null,"runner_name":null,"labels":["self-hosted","ci-fresh"]}]}`)
			}
		default:
			w.WriteHeader(404)
		}
	}))
	t.Cleanup(server.Close)
	f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://")}
	cmd := f.command("review-demand", repo)
	cmd.Stdin = strings.NewReader(testPAT)
	out, err := cmd.Output()
	f.must(err)
	var report struct {
		Jobs        []queuedJob
		Unavailable map[string]string
	}
	f.must(json.Unmarshal(out, &report))
	if len(report.Jobs) != 2 || report.Jobs[0].JobID != 101 || report.Jobs[1].JobID != 102 {
		t.Fatalf("unexpected jobs ordering: %s", out)
	}
	if maxStatuses.Load() < 2 || maxJobs.Load() < 2 {
		t.Fatalf("expected concurrent status (%d) and run-job (%d) scans", maxStatuses.Load(), maxJobs.Load())
	}
	// A later status returning a listing error must not be masked by an earlier status's cancellation.
	slowStatus.Store(true)
	cmd = f.command("review-demand", repo)
	cmd.Stdin = strings.NewReader(testPAT)
	out, _ = cmd.Output()
	f.must(json.Unmarshal(out, &report))
	if report.Unavailable[repo] != "actions_listing_incomplete" {
		t.Fatalf("cancellation masked listing error: %s", out)
	}
}
