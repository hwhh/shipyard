package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"regexp"
	"strings"
)

const deployPolicyFile = "ci-deploy-policy.json"

type workflowPolicy struct {
	jobs, events  []string
	ownerDispatch bool
	tagSignal     bool
	// matrix admits job names that embed a matrix value, such as a reusable caller's rows.
	matrix *regexp.Regexp
}

type deployPolicy struct {
	id        int64
	branch    string
	workflows map[string]workflowPolicy
}

type policyFile map[string]struct {
	ID        int64  `json:"id"`
	Branch    string `json:"branch"`
	Workflows map[string]struct {
		Jobs          []string `json:"jobs"`
		Events        []string `json:"events"`
		Lane          string   `json:"lane"`
		OwnerDispatch bool     `json:"ownerDispatch"`
		TagSignal     bool     `json:"tagSignal"`
		Matrix        *string  `json:"matrix"`
	} `json:"workflows"`
}

// loadDeployPolicy reads the reviewed policy. Each entry names an actual queued job on a default-branch
// workflow; GitHub applies the original trigger and environment rules before releasing job credentials.
// Anything the file does not spell out exactly is refused, and a refusal approves nothing.
func loadDeployPolicy(path string) (map[string]deployPolicy, error) {
	invalid := refusal("invalid_deploy_policy")
	data, err := os.ReadFile(path)
	if err != nil || noDuplicateKeys(data) != nil {
		return nil, invalid
	}
	if exactKeys(data) != nil {
		return nil, invalid
	}
	var file policyFile
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if dec.Decode(&file) != nil || dec.Decode(new(json.RawMessage)) != io.EOF || len(file) == 0 {
		return nil, invalid
	}
	policy := make(map[string]deployPolicy, len(file))
	for repo, e := range file {
		if repo == "" || e.ID <= 0 || e.Branch == "" || len(e.Workflows) == 0 {
			return nil, invalid
		}
		workflows := make(map[string]workflowPolicy, len(e.Workflows))
		for name, w := range e.Workflows {
			if name == "" || strings.ContainsAny(name, `/\`) || w.Lane != deployLabel || !nonEmpty(w.Jobs) || !nonEmpty(w.Events) {
				return nil, invalid
			}
			rule := workflowPolicy{jobs: w.Jobs, events: w.Events, ownerDispatch: w.OwnerDispatch, tagSignal: w.TagSignal}
			if w.Matrix != nil {
				// Wrapping makes the whole job name match, even for a pattern like `^a$|^b`.
				if *w.Matrix == "" {
					return nil, invalid
				}
				// The expression must be valid alone, or `a)|(?:b` would only parse inside the wrapper.
				if _, err = regexp.Compile(*w.Matrix); err != nil {
					return nil, invalid
				}
				if rule.matrix, err = regexp.Compile("^(?:" + *w.Matrix + ")$"); err != nil {
					return nil, invalid
				}
			}
			workflows[name] = rule
		}
		policy[repo] = deployPolicy{id: e.ID, branch: e.Branch, workflows: workflows}
	}
	return policy, nil
}

var (
	entryKeys    = map[string]bool{"id": true, "branch": true, "workflows": true}
	workflowKeys = map[string]bool{"jobs": true, "events": true, "lane": true, "ownerDispatch": true, "tagSignal": true, "matrix": true}
)

// A null would decode to the zero value and silently drop a check such as ownerDispatch.
func isNull(value json.RawMessage) bool { return string(bytes.TrimSpace(value)) == "null" }

// exactKeys allowlists the canonical field names: encoding/json would also match "OwnerDispatch" to
// "ownerDispatch" and let a variant override the reviewed value.
func exactKeys(data []byte) error {
	var entries map[string]map[string]json.RawMessage
	if err := json.Unmarshal(data, &entries); err != nil {
		return err
	}
	for _, entry := range entries {
		for key, value := range entry {
			if !entryKeys[key] || isNull(value) {
				return refusal("unknown_key")
			}
			if key != "workflows" {
				continue
			}
			var workflows map[string]map[string]json.RawMessage
			if err := json.Unmarshal(value, &workflows); err != nil {
				return err
			}
			for _, workflow := range workflows {
				for key := range workflow {
					if !workflowKeys[key] || isNull(workflow[key]) {
						return refusal("unknown_key")
					}
				}
			}
		}
	}
	return nil
}

func nonEmpty(items []string) bool {
	if len(items) == 0 {
		return false
	}
	for _, item := range items {
		if item == "" {
			return false
		}
	}
	return true
}

// noDuplicateKeys rejects a repeated key in any object; encoding/json silently keeps the last.
func noDuplicateKeys(data []byte) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	return walkKeys(dec)
}

func walkKeys(dec *json.Decoder) error {
	tok, err := dec.Token()
	if err != nil {
		return err
	}
	switch tok {
	case json.Delim('['):
		for dec.More() {
			if err := walkKeys(dec); err != nil {
				return err
			}
		}
	case json.Delim('{'):
		seen := map[string]bool{}
		for dec.More() {
			key, err := dec.Token()
			if err != nil {
				return err
			}
			if seen[key.(string)] {
				return refusal("duplicate_key")
			}
			seen[key.(string)] = true
			if err := walkKeys(dec); err != nil {
				return err
			}
		}
	default:
		return nil
	}
	_, err = dec.Token()
	return err
}
