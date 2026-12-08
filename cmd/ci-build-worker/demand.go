package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

type rateLimit struct{ until time.Time }

func (e rateLimit) Error() string { return "actions_rate_limited" }

func (r *repository) get(ctx context.Context, path string, dest any) error {
	_, err := r.getPage(ctx, path, dest, "")
	return err
}

var validRunETag = regexp.MustCompile(`^(W/)?"[!#-~]{1,128}"$`)

const emptyRunsUnchanged refusal = "empty_runs_not_modified"

func (r *repository) getPage(ctx context.Context, path string, dest any, emptyETag string) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://api.github.com/repos/"+r.name+path, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("Authorization", "Bearer "+r.token)
	req.Header.Set("Accept", "application/vnd.github+json")
	if emptyETag != "" {
		req.Header.Set("If-None-Match", emptyETag)
	}
	resp, err := r.http.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if isRateLimited(resp) {
		now := time.Now()
		until := now.Add(time.Minute)
		retry := resp.Header.Get("Retry-After")
		if sec, err := strconv.ParseInt(retry, 10, 32); err == nil && sec > 0 {
			until = now.Add(time.Duration(sec) * time.Second)
		} else if deadline, err := http.ParseTime(retry); err == nil && deadline.After(until) {
			until = deadline
		}
		if reset, err := strconv.ParseInt(resp.Header.Get("X-RateLimit-Reset"), 10, 64); resp.Header.Get("X-RateLimit-Remaining") == "0" && err == nil && time.Unix(reset, 0).After(until) {
			until = time.Unix(reset, 0)
		}
		return "", rateLimit{until}
	}
	etag := resp.Header.Get("ETag")
	// If-None-Match compares the opaque tags regardless of validator strength.
	if resp.StatusCode == http.StatusNotModified && emptyETag != "" && strings.TrimPrefix(etag, "W/") == strings.TrimPrefix(emptyETag, "W/") {
		return emptyETag, emptyRunsUnchanged
	}
	if resp.StatusCode != http.StatusOK {
		return "", refusal("actions_lookup_failed")
	}
	const maxBody = 16 << 20
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return "", err
	}
	if len(data) > maxBody || json.Unmarshal(data, dest) != nil {
		return "", refusal("actions_response_invalid")
	}
	return etag, nil
}

func isRateLimited(resp *http.Response) bool {
	if resp.StatusCode == http.StatusTooManyRequests || (resp.StatusCode >= 400 && resp.Header.Get("Retry-After") != "") {
		return true
	}
	if resp.StatusCode != http.StatusForbidden {
		return false
	}
	if resp.Header.Get("X-RateLimit-Remaining") == "0" {
		return true
	}
	// A secondary limit can arrive without either header on an ordinary 403.
	var body struct{ Message string }
	return json.NewDecoder(io.LimitReader(resp.Body, 8192)).Decode(&body) == nil &&
		strings.Contains(strings.ToLower(body.Message), "secondary rate limit")
}

type githubIdentity struct {
	ID    int64
	Login string
}

type repoMetadata struct {
	ID            int64
	FullName      string `json:"full_name"`
	Private       bool
	Visibility    string
	DefaultBranch string `json:"default_branch"`
	Owner         githubIdentity
}

func (r *repository) verifyPrivate(ctx context.Context) (repoMetadata, error) {
	var m repoMetadata
	if err := r.get(ctx, "", &m); err != nil {
		return m, err
	}
	if !m.Private || m.Visibility != "private" || !strings.EqualFold(r.name, m.FullName) {
		return m, refusal("private_repository_unverified")
	}
	return m, nil
}

type run struct {
	Event, Path     string
	HeadBranch      string `json:"head_branch"`
	HeadSHA         string `json:"head_sha"`
	Repository      repoMetadata
	HeadRepository  repoMetadata `json:"head_repository"`
	Actor           githubIdentity
	TriggeringActor githubIdentity `json:"triggering_actor"`
	ID              int64
	Attempt         int `json:"run_attempt"`
	Status          string
	Conclusion      string
}
type job struct {
	Name       string
	HeadSHA    string `json:"head_sha"`
	HeadBranch string `json:"head_branch"`
	ID         int64
	Run        int64 `json:"run_id"`
	Attempt    *int  `json:"run_attempt"`
	Status     string
	Conclusion string
	Labels     []string
	Created    time.Time       `json:"created_at"`
	RunnerID   json.RawMessage `json:"runner_id"`
	RunnerName json.RawMessage `json:"runner_name"`
}

// Use numbered pages on the fixed repository origin. A changing or truncated
// listing cannot establish demand. Zero maxPages requires the complete listing.
func pages[T any](ctx context.Context, r *repository, path, query, key string, maxPages int, id func(T) int64) ([]T, error) {
	var rows []T
	seen := map[int64]bool{}
	total := -1
	for page := 1; ; page++ {
		var envelope map[string]json.RawMessage
		var emptyETag string
		status := strings.TrimPrefix(query, "&status=")
		cacheable := r.emptyRunETags != nil && key == "workflow_runs" && page == 1
		if cacheable {
			emptyETag = r.emptyRunETags[status]
			delete(r.emptyRunETags, status)
		}
		etag, err := r.getPage(ctx, fmt.Sprintf("%s?per_page=100&page=%d%s", path, page, query), &envelope, emptyETag)
		if err == emptyRunsUnchanged {
			r.emptyRunETags[status] = etag
			return nil, nil
		}
		if err != nil {
			return nil, err
		}
		var count *int
		var batch []T
		// Only status-filtered run searches have GitHub's 1,000-result cap.
		if json.Unmarshal(envelope["total_count"], &count) != nil || count == nil || *count < 0 || (total >= 0 && total != *count) || (key == "workflow_runs" && maxPages == 0 && *count >= 1000) ||
			json.Unmarshal(envelope[key], &batch) != nil || batch == nil || len(batch) > 100 {
			return nil, refusal("actions_listing_incomplete")
		}
		total = *count
		if maxPages > 0 && len(batch) != min(100, total-len(rows)) {
			return nil, refusal("actions_listing_incomplete")
		}
		for _, v := range batch {
			i := id(v)
			if i <= 0 || seen[i] {
				return nil, refusal("actions_listing_inconsistent")
			}
			seen[i] = true
		}
		rows = append(rows, batch...)
		if len(rows) == total {
			if cacheable && total == 0 && validRunETag.MatchString(etag) {
				r.emptyRunETags[status] = etag
			}
			return rows, nil
		}
		if len(batch) == 0 || len(rows) > total {
			return nil, refusal("actions_listing_incomplete")
		}
		if page == maxPages {
			return rows, nil
		}
	}
}

type queuedJob struct {
	Repository  string    `json:"repository"`
	RunID       int64     `json:"run_id"`
	JobID       int64     `json:"job_id"`
	Attempt     int       `json:"attempt"`
	CreatedAt   time.Time `json:"created_at"`
	RunnerLabel string    `json:"runner_label,omitempty"`
	Rollout     bool      `json:"rollout,omitempty"`
}

// rolloutBranch is the exact head branch of Shipyard's own rollout PRs. The
// value is only compared, so a hostile branch name never reaches output.
const rolloutBranch = "ci/shipyard-rollout"

func (j queuedJob) before(other queuedJob) bool {
	return j.CreatedAt.Before(other.CreatedAt) || (j.CreatedAt.Equal(other.CreatedAt) && j.JobID < other.JobID)
}

var activeRunStatuses = []string{"queued", "in_progress", "waiting", "requested", "pending"}

const recentRunPages = 2

type jobApproval func(context.Context, repoMetadata, run, job, []job) (bool, error)

func firstDemandError(parent context.Context, errs []error) error {
	var (
		first, fallback error
		hasRL           bool
		maxRL           rateLimit
	)
	for _, err := range errs {
		if err == nil {
			continue
		}
		var rl rateLimit
		if errors.As(err, &rl) {
			if !hasRL || rl.until.After(maxRL.until) {
				maxRL, hasRL = rl, true
			}
			continue
		}
		if parent.Err() == nil && errors.Is(err, context.Canceled) {
			if fallback == nil {
				fallback = err
			}
			continue
		}
		if first == nil {
			first = err
		}
	}
	if hasRL {
		return maxRL
	}
	if first != nil {
		return first
	}
	return fallback
}

func (r *repository) queuedJobs(ctx context.Context, matchLabels func([]string) (string, bool), approve jobApproval) ([]queuedJob, error) {
	metadata, err := r.verifyPrivate(ctx)
	if err != nil {
		return nil, err
	}
	type runScan struct {
		runs []run
		etag string
		ok   bool
		err  error
	}
	// Status searches can omit active runs even when the unfiltered list shows them.
	// Keep the status searches for older runs and check a bounded recent history too.
	statuses := append(slices.Clone(activeRunStatuses), "")
	results := make([]runScan, len(statuses))
	fetchRuns := func(scanCtx context.Context, i int, status string) error {
		sub := *r
		sub.emptyRunETags = nil
		if status != "" && r.emptyRunETags != nil {
			sub.emptyRunETags = map[string]string{}
			if tag, ok := r.emptyRunETags[status]; ok {
				sub.emptyRunETags[status] = tag
			}
		}
		query, maxPages := "", recentRunPages
		if status != "" {
			query, maxPages = "&status="+status, 0
		}
		runs, err := pages(scanCtx, &sub, "/actions/runs", query, "workflow_runs", maxPages, func(v run) int64 { return v.ID })
		if err != nil {
			results[i].err = err
			return err
		}
		tag, ok := sub.emptyRunETags[status]
		results[i] = runScan{runs: runs, etag: tag, ok: ok}
		return nil
	}
	// Probe the first status before fanning out so a rate-limited or forbidden
	// repository fails fast on a single request.
	if err := fetchRuns(ctx, 0, statuses[0]); err != nil {
		return nil, err
	}
	scanCtx, cancelScan := context.WithCancel(ctx)
	defer cancelScan()
	var scanWG sync.WaitGroup
	for i := 1; i < len(statuses); i++ {
		scanWG.Add(1)
		go func(i int, status string) {
			defer scanWG.Done()
			if fetchRuns(scanCtx, i, status) != nil {
				cancelScan()
			}
		}(i, statuses[i])
	}
	scanWG.Wait()
	scanErrs := make([]error, len(results))
	for i, res := range results {
		scanErrs[i] = res.err
	}
	if err := firstDemandError(ctx, scanErrs); err != nil {
		return nil, err
	}
	if r.emptyRunETags != nil {
		for i, status := range activeRunStatuses {
			if results[i].ok {
				r.emptyRunETags[status] = results[i].etag
			} else {
				delete(r.emptyRunETags, status)
			}
		}
	}

	seen := map[int64]int{}
	var uniqueRuns []run
	for i, status := range statuses {
		for _, v := range results[i].runs {
			previous := seen[v.ID]
			if v.Attempt <= 0 || v.Status == "" || (status != "" && v.Status != status) || (previous != 0 && previous != v.Attempt) {
				return nil, refusal("actions_run_inconsistent")
			}
			if status == "" && !slices.Contains(activeRunStatuses, v.Status) {
				continue
			}
			if previous != 0 {
				continue
			}
			seen[v.ID] = v.Attempt
			uniqueRuns = append(uniqueRuns, v)
		}
	}

	jobsByRun := make([][]job, len(uniqueRuns))
	jobErrs := make([]error, len(uniqueRuns))
	if len(uniqueRuns) > 0 {
		jobsCtx, cancelJobs := context.WithCancel(ctx)
		defer cancelJobs()
		sem := make(chan struct{}, 4)
		var jobsWG sync.WaitGroup
		for i, v := range uniqueRuns {
			jobsWG.Add(1)
			go func(i int, v run) {
				defer jobsWG.Done()
				select {
				case sem <- struct{}{}:
					defer func() { <-sem }()
				case <-jobsCtx.Done():
					jobErrs[i] = jobsCtx.Err()
					return
				}
				sub := *r
				sub.emptyRunETags = nil
				jobs, err := pages(jobsCtx, &sub, fmt.Sprintf("/actions/runs/%d/attempts/%d/jobs", v.ID, v.Attempt), "", "jobs", 0, func(j job) int64 { return j.ID })
				if err != nil {
					jobErrs[i] = err
					cancelJobs()
					return
				}
				jobsByRun[i] = jobs
			}(i, v)
		}
		jobsWG.Wait()
		if err := firstDemandError(ctx, jobErrs); err != nil {
			return nil, err
		}
	}

	var eligible []queuedJob
	for i, v := range uniqueRuns {
		jobs := jobsByRun[i]
		for _, j := range jobs {
			if j.Run != v.ID || (j.Attempt != nil && *j.Attempt != v.Attempt) {
				return nil, refusal("actions_job_inconsistent")
			}
			runnerLabel, matches := matchLabels(j.Labels)
			if j.Status != "queued" || !matches {
				continue
			}
			var id int64
			var name string
			if json.Unmarshal(j.RunnerID, &id) != nil || json.Unmarshal(j.RunnerName, &name) != nil || id < 0 {
				return nil, refusal("actions_assignment_unknown")
			}
			if id == 0 && name == "" {
				if j.Created.IsZero() {
					return nil, refusal("actions_creation_time_unknown")
				}
				if approve != nil {
					ok, err := approve(ctx, metadata, v, j, jobs)
					if err != nil {
						return nil, err
					}
					if !ok {
						continue
					}
				}
				// Only the review lane (no approval hook) prioritizes; deploy rows stay unchanged.
				rollout := approve == nil && v.HeadBranch == rolloutBranch
				eligible = append(eligible, queuedJob{r.name, v.ID, j.ID, v.Attempt, j.Created.UTC(), runnerLabel, rollout})
			}
		}
	}
	return eligible, nil
}
