package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"sort"
	"strings"
	"time"
	"unicode"
)

const reviewOwnerPrefix = "hwhh/"

func ascii(s string) bool {
	return !strings.ContainsFunc(s, func(c rune) bool { return c > unicode.MaxASCII })
}

func matchFreshLabels(labels []string) (string, bool) {
	if len(labels) != 2 || !ascii(labels[0]) || !ascii(labels[1]) {
		return "", false
	}
	a, b := strings.ToLower(labels[0]), strings.ToLower(labels[1])
	if b == "self-hosted" {
		a, b = b, a
	}
	if a != "self-hosted" {
		return "", false
	}
	if b == "ci-fresh-vm" {
		return b, true
	}
	return "", b == "ci-fresh" // The original container rows have no runner_label.
}

// owner, when set, is the one account every roster repository must belong to.
func reviewRoster(repos []string, owner string) (map[string]bool, error) {
	if len(repos) == 0 || len(repos) > 64 {
		return nil, refusal("invalid_review_roster")
	}
	seen := map[string]bool{}
	for _, repo := range repos {
		name := strings.ToLower(repo)
		if !ascii(repo) || !strings.HasPrefix(name, owner) || !validRepo(name) || seen[name] {
			return nil, refusal("invalid_review_roster")
		}
		seen[name] = true
	}
	return seen, nil
}

func (r runtime) freshDemand(ctx context.Context, mode string, repos []string, in io.Reader, out io.Writer) error {
	conditional := len(repos) > 0 && repos[0] == "--empty-run-etags"
	if conditional {
		repos = repos[1:]
	}
	// The deploy policy is the owner allowlist for deploy-demand.
	owner := reviewOwnerPrefix
	if mode == "deploy-demand" {
		owner = ""
	}
	if _, err := reviewRoster(repos, owner); err != nil {
		return err
	}
	var policy map[string]deployPolicy
	if mode == "deploy-demand" {
		var err error
		if policy, err = loadDeployPolicy(r.policyPath); err != nil {
			return err
		}
		for _, name := range repos {
			if _, ok := policy[name]; !ok {
				return refusal("invalid_deploy_roster")
			}
		}
	}
	var input struct {
		Token         string                       `json:"token"`
		EmptyRunETags map[string]map[string]string `json:"empty_run_etags"`
	}
	if conditional {
		// At most 64 repositories, five status validators per repository and the bearer.
		const maxInput = 128 << 10
		data, err := io.ReadAll(io.LimitReader(in, maxInput+1))
		if err != nil || len(data) > maxInput || json.Unmarshal(data, &input) != nil {
			return refusal("invalid_review_request")
		}
		in = strings.NewReader(input.Token)
	}
	token, err := readCredential(in)
	if err != nil {
		return err
	}
	result := struct {
		EmptyRunETags map[string]map[string]string `json:"empty_run_etags,omitempty"`
		Jobs          []queuedJob                  `json:"jobs"`
		Unavailable   map[string]string            `json:"unavailable"`
		RetryAt       *time.Time                   `json:"retry_at,omitempty"`
	}{Jobs: []queuedJob{}, Unavailable: map[string]string{}}
	if conditional {
		result.EmptyRunETags = make(map[string]map[string]string)
	}
	h := r.httpClient()
	for i, name := range repos {
		repo := repository{http: h, token: token, name: name, deploy: policy[name]}
		if conditional {
			repo.emptyRunETags = make(map[string]string)
			for _, status := range activeRunStatuses {
				if tag := input.EmptyRunETags[name][status]; validRunETag.MatchString(tag) {
					repo.emptyRunETags[status] = tag
				}
			}
		}
		match := matchFreshLabels
		var approve jobApproval
		if mode == "deploy-demand" {
			match, approve = matchDeployLabels, repo.approveDeployJob
		}
		jobs, err := repo.queuedJobs(ctx, match, approve)
		if err == nil {
			if len(repo.emptyRunETags) > 0 {
				result.EmptyRunETags[name] = repo.emptyRunETags
			}
			result.Jobs = append(result.Jobs, jobs...)
			continue
		}
		var limit rateLimit
		if errors.As(err, &limit) {
			retry := limit.until.UTC()
			result.RetryAt = &retry
			for _, remaining := range repos[i:] {
				result.Unavailable[remaining] = limit.Error()
			}
			break
		}
		// Network and decoder errors may contain upstream data.
		reason := refusal("actions_lookup_failed")
		errors.As(err, &reason)
		result.Unavailable[name] = string(reason)
	}
	sort.Slice(result.Jobs, func(i, j int) bool {
		return result.Jobs[i].before(result.Jobs[j])
	})
	if err := json.NewEncoder(out).Encode(result); err != nil {
		return err
	}
	if len(result.Unavailable) == len(repos) {
		return refusal("review_demand_unavailable")
	}
	return nil
}
