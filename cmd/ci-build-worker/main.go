// ci-build-worker reports verified GitHub Actions demand and receives signed queue wakeups.
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	goruntime "runtime"
	"strings"
	"time"
)

var repoName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,38}/[a-z0-9_.-]{1,100}$`)

func validRepo(repo string) bool {
	_, name, _ := strings.Cut(repo, "/")
	return repoName.MatchString(repo) && name != "." && name != ".."
}

type refusal string

func (e refusal) Error() string { return string(e) }

// policyPath is the deploy policy file; only deploy-demand reads it.
type runtime struct {
	transport  http.RoundTripper
	policyPath string
}

type githubOrigin struct{ next http.RoundTripper }

func (g githubOrigin) RoundTrip(req *http.Request) (*http.Response, error) {
	host := req.URL.Host
	if req.URL.Scheme != "https" || req.URL.User != nil ||
		(host != "api.github.com" && !strings.HasSuffix(host, ".actions.githubusercontent.com")) {
		return nil, refusal("unexpected_github_origin")
	}
	return g.next.RoundTrip(req)
}

type repository struct {
	http          *http.Client
	token         string
	name          string
	deploy        deployPolicy // zero outside deploy-demand
	emptyRunETags map[string]string
}

func readCredential(in io.Reader) (string, error) {
	data, err := io.ReadAll(io.LimitReader(in, 8192))
	token := strings.TrimSpace(string(data))
	if err != nil || len(data) == 8192 || token == "" || strings.ContainsFunc(token, func(c rune) bool { return c < '!' || c > '~' }) {
		return "", refusal("invalid_credential")
	}
	return token, nil
}

func (r runtime) httpClient() *http.Client {
	return &http.Client{
		Transport:     githubOrigin{r.transport},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Timeout:       20 * time.Second,
	}
}

func (r runtime) run(ctx context.Context, args []string, out io.Writer) error {
	if len(args) == 0 {
		return refusal("usage: ci-build-worker {review-demand,deploy-demand} OWNER/REPO... | review-webhook CONFIG-DIR WAKE-DIR")
	}
	if len(args) == 3 && args[0] == "review-webhook" {
		return serveReviewWebhook(args[1], args[2])
	}
	if args[0] == "review-demand" || args[0] == "deploy-demand" {
		return r.freshDemand(ctx, args[0], args[1:], os.Stdin, out)
	}
	return refusal("invalid_command")
}

func main() {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.MaxIdleConnsPerHost = goruntime.GOMAXPROCS(0) + 1
	transport.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintln(os.Stderr, "worker_operation_unconfirmed")
		os.Exit(1)
	}
	os.Exit(cli(runtime{transport, filepath.Join(filepath.Dir(exe), deployPolicyFile)}, os.Args[1:], os.Stdout, os.Stderr))
}

func cli(r runtime, args []string, out, errOut io.Writer) (code int) {
	defer func() {
		// Upstream can panic on a malformed response, and its error strings can contain tokens.
		if recover() != nil {
			fmt.Fprintln(errOut, "worker_or_service_response_invalid")
			code = 1
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	err := r.run(ctx, args, out)
	if err == nil {
		return 0
	}
	var reason refusal
	if errors.As(err, &reason) {
		fmt.Fprintln(errOut, reason)
	} else {
		fmt.Fprintln(errOut, "worker_operation_unconfirmed")
	}
	return 1
}
