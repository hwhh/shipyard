package main

import (
	"context"
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

const deployLabel = "ci-deploy-vm-02"
const deployOwnerID = 17745809

var releaseOwner = githubIdentity{ID: deployOwnerID, Login: "hwhh"}

var gitSHA = regexp.MustCompile(`^[0-9a-f]{40}$`)

func matchDeployLabels(labels []string) (string, bool) {
	if len(labels) != 2 || !ascii(labels[0]) || !ascii(labels[1]) {
		return "", false
	}
	a, b := strings.ToLower(labels[0]), strings.ToLower(labels[1])
	if a == deployLabel && b == "self-hosted" || a == "self-hosted" && b == deployLabel {
		return deployLabel, true
	}
	return "", false
}

type gitObject struct{ Type, SHA string }
type gitRef struct {
	Ref    string
	Object gitObject
}

func (r *repository) refCommit(ctx context.Context, namespace, name string) (string, error) {
	ref := namespace + "/" + name
	var current gitRef
	if err := r.get(ctx, "/git/ref/"+namespace+"/"+url.PathEscape(name), &current); err != nil {
		return "", err
	}
	if current.Ref != "refs/"+ref {
		return "", refusal("deploy_ref_unverified")
	}
	obj := current.Object
	// Git permits annotated tags to point to other annotated tags. Bound API work on malformed chains.
	for depth := 0; depth <= 8 && gitSHA.MatchString(obj.SHA); depth++ {
		if obj.Type == "commit" {
			return obj.SHA, nil
		}
		if namespace != "tags" || obj.Type != "tag" || depth == 8 {
			break
		}
		var tag struct {
			SHA    string
			Object gitObject
		}
		if err := r.get(ctx, "/git/tags/"+obj.SHA, &tag); err != nil {
			return "", err
		}
		if tag.SHA != obj.SHA {
			break
		}
		obj = tag.Object
	}
	return "", refusal("deploy_ref_unverified")
}

var signalJobName = regexp.MustCompile(`^Verify release signal ([1-9][0-9]{0,18})\.([1-9][0-9]{0,8})$`)

func (r *repository) signalRun(ctx context.Context, parent run, siblings []job) (run, bool, error) {
	if parent.Attempt > 1 {
		// GitHub retains successful dependencies and their outputs when only a failed publisher is retried.
		history, err := pages(ctx, r, fmt.Sprintf("/actions/runs/%d/jobs", parent.ID), "&filter=all", "jobs", 0, func(j job) int64 { return j.ID })
		if err != nil {
			return run{}, false, err
		}
		siblings = history
	}
	var latest job
	var signal []string
	seen := map[int]bool{}
	for _, sibling := range siblings {
		match := signalJobName.FindStringSubmatch(sibling.Name)
		if match == nil {
			continue
		}
		if sibling.Run != parent.ID || sibling.HeadSHA != parent.HeadSHA || sibling.HeadBranch != parent.HeadBranch ||
			sibling.Attempt == nil || *sibling.Attempt < 1 || *sibling.Attempt > parent.Attempt ||
			seen[*sibling.Attempt] || (signal != nil && sibling.Name != latest.Name) {
			return run{}, false, nil
		}
		seen[*sibling.Attempt] = true
		if latest.Attempt == nil || *sibling.Attempt > *latest.Attempt {
			latest, signal = sibling, match
		}
	}
	if signal == nil || latest.Status != "completed" || latest.Conclusion != "success" {
		return run{}, false, nil
	}
	id, err := strconv.ParseInt(signal[1], 10, 64)
	if err != nil || id == parent.ID {
		return run{}, false, nil
	}
	attempt, _ := strconv.Atoi(signal[2]) // At most nine decimal digits.
	var source run
	if err := r.get(ctx, fmt.Sprintf("/actions/runs/%d/attempts/%d", id, attempt), &source); err != nil {
		return run{}, false, err
	}
	return source, source.ID == id && source.Attempt == attempt && source.Status == "completed" &&
		source.Conclusion == "success" && source.Path == ".github/workflows/release-tag.yml" &&
		source.Event == "push" && source.Actor == releaseOwner && source.TriggeringActor == releaseOwner &&
		strings.HasPrefix(source.HeadBranch, "v") && !strings.Contains(source.HeadBranch, "/") &&
		gitSHA.MatchString(source.HeadSHA), nil
}

// GitHub shortens both branch and tag names in Actions run metadata.
func (r *repository) unambiguousRef(ctx context.Context, namespace, name string) (bool, error) {
	var refs []gitRef
	if err := r.get(ctx, "/git/matching-refs/"+namespace+"/"+url.PathEscape(name), &refs); err != nil {
		return false, err
	}
	if refs == nil {
		return false, refusal("deploy_ref_unverified")
	}
	opposite := "refs/" + namespace + "/" + name
	for _, ref := range refs {
		if !strings.HasPrefix(ref.Ref, opposite) {
			return false, refusal("deploy_ref_unverified")
		}
		if ref.Ref == opposite {
			return false, nil
		}
	}
	return true, nil
}

func (r *repository) isAncestor(ctx context.Context, sha, tip string) (bool, error) {
	if sha == tip {
		return true, nil
	}
	var ancestry struct {
		Status    string
		Base      struct{ SHA string } `json:"base_commit"`
		MergeBase struct{ SHA string } `json:"merge_base_commit"`
	}
	if err := r.get(ctx, "/compare/"+sha+"..."+tip+"?per_page=1", &ancestry); err != nil {
		return false, err
	}
	if ancestry.Base.SHA != sha || !gitSHA.MatchString(ancestry.MergeBase.SHA) {
		return false, refusal("deploy_ancestry_unverified")
	}
	return ancestry.Status == "ahead" && ancestry.MergeBase.SHA == sha, nil
}

func (r *repository) approveDeployJob(ctx context.Context, meta repoMetadata, v run, j job, siblings []job) (bool, error) {
	p := r.deploy
	sameRepo := func(m repoMetadata) bool {
		return m.ID == p.id && m.Private && m.FullName == r.name && m.Owner == releaseOwner
	}
	if !sameRepo(meta) || meta.DefaultBranch != p.branch {
		return false, refusal("deploy_repository_unverified")
	}
	file, workflowPath := strings.CutPrefix(v.Path, ".github/workflows/")
	rule, exists := p.workflows[file]
	if !workflowPath || !exists || !slices.Contains(rule.events, v.Event) {
		return false, nil
	}
	matrixJob := rule.matrix != nil && rule.matrix.MatchString(j.Name)
	if !sameRepo(v.Repository) || !sameRepo(v.HeadRepository) || (!slices.Contains(rule.jobs, j.Name) && !matrixJob) ||
		!gitSHA.MatchString(v.HeadSHA) || j.HeadSHA != v.HeadSHA || j.HeadBranch != v.HeadBranch ||
		v.HeadBranch != p.branch || j.Attempt == nil || *j.Attempt != v.Attempt {
		return false, nil
	}
	if rule.tagSignal && v.Attempt != 1 && v.TriggeringActor != releaseOwner {
		return false, nil
	}
	if rule.ownerDispatch && v.Event == "workflow_dispatch" && (v.Actor != releaseOwner || v.TriggeringActor != releaseOwner) {
		return false, nil
	}
	if ok, err := r.unambiguousRef(ctx, "tags", p.branch); err != nil || !ok {
		return false, err
	}
	tip, err := r.refCommit(ctx, "heads", p.branch)
	if err != nil {
		return false, err
	}
	if ok, err := r.isAncestor(ctx, v.HeadSHA, tip); err != nil || !ok || !rule.tagSignal {
		return ok, err
	}
	source, ok, err := r.signalRun(ctx, v, siblings)
	if err != nil || !ok || !sameRepo(source.Repository) || !sameRepo(source.HeadRepository) {
		return false, err
	}
	if ok, err := r.unambiguousRef(ctx, "heads", source.HeadBranch); err != nil || !ok {
		return false, err
	}
	tag, err := r.refCommit(ctx, "tags", source.HeadBranch)
	if err != nil || tag != source.HeadSHA {
		return false, err
	}
	return r.isAncestor(ctx, source.HeadSHA, v.HeadSHA)
}
