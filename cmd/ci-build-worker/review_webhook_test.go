package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestReviewWebhook(t *testing.T) {
	dir := t.TempDir()
	key := []byte("fixture-only")
	marker := filepath.Join(dir, "alpha")
	for name, value := range map[string]string{"hmac-secret": string(key), "installation-id": "2", "ci-fresh-repos.json": `["hwhh/Alpha"]`, "alpha": ""} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	hook, err := loadReviewHook(dir, filepath.Join(dir, "hmac-secret"), dir)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(hook)
	defer srv.Close()
	const valid = `{"installation":{"id":2},"repository":{"full_name":"hwhh/ALPHA","private":true},"workflow_job":{"id":7,"labels":["CI-FRESH","self-hosted"]},"action":"queued"}`
	for _, tc := range []struct {
		name, method, path, event, body string
		code                            int
		wake                            bool
	}{
		{"queued", "POST", webhookPath, "workflow_job", valid, 204, true},
		{"queued_vm", "POST", webhookPath, "workflow_job", strings.Replace(valid, "CI-FRESH", "ci-fresh-vm", 1), 204, true},
		{"extra_vm_label", "POST", webhookPath, "workflow_job", strings.Replace(valid, `"CI-FRESH"`, `"ci-fresh-vm","extra"`, 1), 204, false},
		{"duplicate", "POST", webhookPath, "workflow_job", valid, 204, true},
		{"in_progress", "POST", webhookPath, "workflow_job", strings.Replace(valid, "queued", "in_progress", 1), 204, false},
		{"completed", "POST", webhookPath, "workflow_job", strings.Replace(valid, "queued", "completed", 1), 204, true},
		{"ping", "POST", webhookPath, "ping", "{}", 204, false},
		{"wrong method", "GET", webhookPath, "workflow_job", valid, 405, false},
		{"wrong route", "POST", "/other", "workflow_job", valid, 404, false},
		{"invalid signature", "POST", webhookPath, "workflow_job", valid, 401, false},
		{"malformed", "POST", webhookPath, "workflow_job", "{", 400, false},
		{"oversized", "POST", webhookPath, "workflow_job", strings.Repeat(" ", maxWebhookBody+1), 413, false},
		{"wrong installation", "POST", webhookPath, "workflow_job", strings.Replace(valid, `"id":2`, `"id":3`, 1), 204, false},
		{"public", "POST", webhookPath, "workflow_job", strings.Replace(valid, "true", "false", 1), 204, false},
		{"unenrolled", "POST", webhookPath, "workflow_job", strings.Replace(valid, "ALPHA", "beta", 1), 204, false},
		{"build", "POST", webhookPath, "workflow_job", strings.Replace(valid, "CI-FRESH", "build", 1), 204, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			past := time.Unix(1, 0)
			if err := os.Chtimes(marker, past, past); err != nil {
				t.Fatal(err)
			}
			body := []byte(tc.body)
			req, err := http.NewRequest(tc.method, srv.URL+tc.path, bytes.NewReader(body))
			if err != nil {
				t.Fatal(err)
			}
			mac := hmac.New(sha256.New, key)
			mac.Write(body)
			if tc.name == "invalid signature" {
				mac.Write([]byte("different raw body"))
			}
			req.Header.Set("X-Hub-Signature-256", "sha256="+hex.EncodeToString(mac.Sum(nil)))
			req.Header.Set("X-GitHub-Event", tc.event)
			resp, err := srv.Client().Do(req)
			if err != nil {
				t.Fatal(err)
			}
			resp.Body.Close()
			info, err := os.Stat(marker)
			if err != nil || resp.StatusCode != tc.code || info.ModTime().After(past) != tc.wake || info.Size() != 0 {
				t.Fatalf("HTTP %d, marker %v (%v)", resp.StatusCode, info, err)
			}
		})
	}
}
