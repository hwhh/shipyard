package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const webhookPath = "/github/workflow-job"
const maxWebhookBody = 1 << 20

type reviewHook struct {
	secret       []byte
	installation int64
	repos        map[string]bool
	wakes        string
	slots        chan struct{}
}

func (h reviewHook) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != webhookPath || r.URL.RawQuery != "" {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	sig, ok := strings.CutPrefix(r.Header.Get("X-Hub-Signature-256"), "sha256=")
	digest, err := hex.DecodeString(sig)
	if !ok || err != nil || len(digest) != sha256.Size {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	select {
	case h.slots <- struct{}{}:
		defer func() { <-h.slots }()
	default:
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxWebhookBody))
	if err != nil {
		w.WriteHeader(http.StatusRequestEntityTooLarge)
		return
	}
	mac := hmac.New(sha256.New, h.secret)
	mac.Write(body)
	if !hmac.Equal(digest, mac.Sum(nil)) {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	if r.Header.Get("X-GitHub-Event") != "workflow_job" {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	var event struct {
		Action       string
		Installation struct{ ID int64 }
		Repository   struct {
			FullName string `json:"full_name"`
			Private  bool
		}
		Job struct {
			ID     int64
			Labels []string
		} `json:"workflow_job"`
	}
	if json.Unmarshal(body, &event) != nil || event.Installation.ID <= 0 || event.Repository.FullName == "" || event.Job.ID <= 0 || event.Action == "" {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	repo := strings.ToLower(event.Repository.FullName)
	_, fresh := matchFreshLabels(event.Job.Labels)
	if event.Installation.ID == h.installation && event.Repository.Private && ascii(event.Repository.FullName) && h.repos[repo] && fresh {
		switch event.Action {
		case "queued", "completed":
			// Only the host administrator can create or replace these fixed entries.
			path := filepath.Join(h.wakes, strings.TrimPrefix(repo, "hwhh/"))
			info, err := os.Lstat(path)
			if err != nil || !info.Mode().IsRegular() {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			now := time.Now()
			if os.Chtimes(path, now, now) != nil {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

func loadReviewHook(config, credential, wakes string) (reviewHook, error) {
	var hook reviewHook
	file, err := os.Open(credential)
	if err != nil {
		return hook, refusal("webhook_secret_unavailable")
	}
	defer file.Close()
	secret, err := readCredential(file)
	if err != nil {
		return hook, err
	}
	id, err := os.ReadFile(filepath.Join(config, "installation-id"))
	if err != nil {
		return hook, refusal("webhook_installation_unavailable")
	}
	installation, err := strconv.ParseInt(strings.TrimSpace(string(id)), 10, 64)
	if err != nil || installation <= 0 {
		return hook, refusal("invalid_webhook_installation")
	}
	var repos []string
	rosterFile, err := os.ReadFile(filepath.Join(config, "ci-fresh-repos.json"))
	if err != nil || json.Unmarshal(rosterFile, &repos) != nil {
		return hook, refusal("invalid_review_roster")
	}
	roster, err := reviewRoster(repos, reviewOwnerPrefix)
	return reviewHook{[]byte(secret), installation, roster, wakes, make(chan struct{}, 8)}, err
}

func serveReviewWebhook(config, wakes string) error {
	hook, err := loadReviewHook(config, filepath.Join(os.Getenv("CREDENTIALS_DIRECTORY"), "hmac-secret"), wakes)
	if err != nil {
		return err
	}
	host := os.Getenv("SHIPYARD_WEBHOOK_ADDRESS")
	if host == "" {
		host = "127.0.0.1"
	}
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.Is4() || !(ip.IsLoopback() || ip.IsPrivate()) {
		return refusal("invalid_webhook_address")
	}
	srv := http.Server{
		Addr: net.JoinHostPort(host, "9831"), Handler: hook, MaxHeaderBytes: 16 << 10,
		ReadHeaderTimeout: 3 * time.Second, ReadTimeout: 6 * time.Second,
		WriteTimeout: 8 * time.Second, IdleTimeout: 10 * time.Second,
		ErrorLog: log.New(io.Discard, "", 0),
	}
	return srv.ListenAndServe()
}
