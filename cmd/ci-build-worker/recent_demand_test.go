package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
)

func TestReviewDemandRecentRunsCLI(t *testing.T) {
	const repo = "hwhh/shipyard"
	for _, tc := range []struct{ name, unavailable string }{
		{"recover behind completed history", ""},
		{"invalid recent run ID", "actions_listing_inconsistent"},
		{"duplicate run across recent pages", "actions_listing_inconsistent"},
		{"short recent page", "actions_listing_incomplete"},
		{"filtered status mismatch", "actions_run_inconsistent"},
		{"conflicting active attempts", "actions_run_inconsistent"},
		{"newer completed attempt", "actions_run_inconsistent"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var overlapReads atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				path := strings.TrimPrefix(r.URL.Path, "/repos/"+repo)
				switch path {
				case "":
					fmt.Fprintf(w, `{"full_name":%q,"private":true,"visibility":"private"}`, repo)
				case "/actions/runs":
					query := r.URL.Query()
					rows := []map[string]any{}
					add := func(id, attempt int, status string) {
						rows = append(rows, map[string]any{"id": id, "run_attempt": attempt, "status": status})
					}
					count := 0
					switch query.Get("status") {
					case "in_progress":
						status := "in_progress"
						if tc.name == "filtered status mismatch" {
							status = "completed"
						}
						add(10, 3, status) // Old rerun visible in a status search only.
						add(21, 1, "in_progress")
						count = len(rows)
					case "":
						count = 1201
						switch query.Get("page") {
						case "1":
							for id := 300; id > 200; id-- {
								add(id, 1, "completed")
							}
						case "2":
							for id := 200; id > 102; id-- {
								add(id, 1, "completed")
							}
							switch tc.name {
							case "conflicting active attempts":
								add(21, 2, "in_progress")
							case "newer completed attempt":
								add(21, 2, "completed")
							default:
								add(21, 1, "in_progress") // One run appears in both lists.
							}
							switch tc.name {
							case "invalid recent run ID":
								add(0, 1, "completed")
							case "duplicate run across recent pages":
								add(201, 1, "completed")
							case "short recent page":
							default:
								add(20, 1, "queued") // Missing from every status search.
							}
						default:
							t.Errorf("unexpected recent page %s", query.Get("page"))
							w.WriteHeader(404)
							return
						}
					}
					json.NewEncoder(w).Encode(map[string]any{"total_count": count, "workflow_runs": rows})
				case "/actions/runs/10/attempts/3/jobs", "/actions/runs/20/attempts/1/jobs", "/actions/runs/21/attempts/1/jobs":
					var runID, attempt int
					fmt.Sscanf(path, "/actions/runs/%d/attempts/%d/jobs", &runID, &attempt)
					if runID == 21 {
						overlapReads.Add(1)
					}
					fmt.Fprintf(w, `{"total_count":1,"jobs":[{"id":%d,"run_id":%d,"run_attempt":%d,"status":"queued","created_at":"2026-11-01T00:00:00Z","runner_id":null,"runner_name":null,"labels":["self-hosted","ci-fresh-vm"]}]}`, 100+runID, runID, attempt)
				default:
					t.Errorf("unexpected API path %s", path)
					w.WriteHeader(404)
				}
			}))
			defer server.Close()
			f := fixture{T: t, host: strings.TrimPrefix(server.URL, "http://")}
			cmd := f.command("review-demand", repo)
			cmd.Stdin = strings.NewReader(testPAT)
			raw, err := cmd.Output()
			if (err != nil) != (tc.unavailable != "") {
				t.Fatalf("unexpected CLI exit %v: %s", err, raw)
			}
			var out struct {
				Jobs        []queuedJob
				Unavailable map[string]string
			}
			f.must(json.Unmarshal(raw, &out))
			var got, want []int64
			if tc.unavailable == "" {
				want = []int64{110, 120, 121}
			}
			for _, j := range out.Jobs {
				got = append(got, j.JobID)
			}
			if !reflect.DeepEqual(got, want) || out.Unavailable[repo] != tc.unavailable {
				t.Fatalf("unexpected jobs or availability: %s", raw)
			}
			if tc.unavailable == "" && overlapReads.Load() != 1 {
				t.Fatalf("shared run queried %d times", overlapReads.Load())
			}
		})
	}
}
