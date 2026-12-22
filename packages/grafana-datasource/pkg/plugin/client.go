package plugin

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"sync"
)

// ketError is a failed call: what happened and how to fix it, with the HTTP status Grafana shows.
type ketError struct {
	status int
	msg    string
}

func (e *ketError) Error() string { return e.msg }

func badRequest(format string, a ...any) error {
	return &ketError{http.StatusBadRequest, fmt.Sprintf(format, a...)}
}

func statusOf(err error) int {
	var e *ketError
	if errors.As(err, &e) {
		return e.status
	}
	return http.StatusBadGateway
}

type client struct {
	http *http.Client
	s    Settings

	mu  sync.Mutex
	env *environment
}

type environment struct {
	ID        string `json:"id"`
	ProjectID string `json:"project_id"`
}

// envPath is the environment in a path: `current` is the one an environment-bound key belongs to.
func (c *client) envPath() string {
	if c.s.EnvID == "" {
		return "current"
	}
	return c.s.EnvID
}

// projectPath is the project the insight and annotation lists read.
func (c *client) projectPath(ctx context.Context) (string, error) {
	if c.s.ProjectID != "" {
		return c.s.ProjectID, nil
	}
	if c.s.EnvID == "" {
		return "current", nil
	}
	env, err := c.environment(ctx)
	if err != nil {
		return "", fmt.Errorf("looking up the environment's project: %w. If the key has no projects:read, set the project ID in the data source settings", err)
	}
	return env.ProjectID, nil
}

func (c *client) environmentID(ctx context.Context) (string, error) {
	if c.s.EnvID != "" {
		return c.s.EnvID, nil
	}
	env, err := c.environment(ctx)
	if err != nil {
		return "", fmt.Errorf("looking up the key's environment: %w. If the key has no projects:read, set the environment ID in the data source settings", err)
	}
	return env.ID, nil
}

// environment resolves the configured environment once per data source instance.
func (c *client) environment(ctx context.Context) (*environment, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.env != nil {
		return c.env, nil
	}
	var env environment
	if err := c.do(ctx, http.MethodGet, "environments/"+c.envPath(), nil, nil, &env); err != nil {
		return nil, err
	}
	c.env = &env
	return c.env, nil
}

// do calls one Op of the Ket API and decodes its JSON answer into out.
func (c *client) do(ctx context.Context, method, path string, query url.Values, body, out any) error {
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(b)
	}

	target := c.s.url + "/api/v1/" + path
	if len(query) > 0 {
		target += "?" + query.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, method, target, reader)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.s.apiKey)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	res, err := c.http.Do(req)
	if err != nil {
		return c.transportError(ctx, err)
	}
	defer func() { _ = res.Body.Close() }()

	limit := int64(c.s.MaxResponseMB) << 20
	raw, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if err != nil {
		return c.transportError(ctx, err)
	}
	if int64(len(raw)) > limit {
		return &ketError{http.StatusRequestEntityTooLarge, fmt.Sprintf("Ket's answer is larger than %d MB: narrow the time range, add a LIMIT, or raise \"Maximum response\" in the data source settings", c.s.MaxResponseMB)}
	}
	if res.StatusCode >= 300 {
		return problem(res, raw)
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return &ketError{http.StatusBadGateway, fmt.Sprintf("%s did not answer with Ket's JSON (content type %q): check that the URL is Ket's own address and that no login page or proxy sits in front of it", c.s.url, res.Header.Get("Content-Type"))}
	}
	return nil
}

func (c *client) transportError(ctx context.Context, err error) error {
	if errors.Is(ctx.Err(), context.Canceled) {
		return ctx.Err()
	}
	var ne net.Error
	if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &ne) && ne.Timeout()) {
		return &ketError{http.StatusGatewayTimeout, fmt.Sprintf("no answer from Ket within %d s: narrow the time range, or raise \"Timeout\" in the data source settings", c.s.TimeoutSeconds)}
	}
	var ue *url.Error
	if errors.As(err, &ue) {
		err = ue.Err
	}
	return &ketError{http.StatusBadGateway, fmt.Sprintf("Grafana's server cannot reach Ket at %s: %v. Check the URL, DNS, firewall and TLS certificate from the Grafana host", c.s.url, err)}
}

// problem turns an RFC 9457 answer into a message that also says how to fix it.
func problem(res *http.Response, raw []byte) error {
	var p struct {
		Title     string `json:"title"`
		Code      string `json:"code"`
		RequestID string `json:"request_id"`
	}
	_ = json.Unmarshal(raw, &p)
	if p.Title == "" {
		p.Title = http.StatusText(res.StatusCode)
	}

	fix, status := "", res.StatusCode
	switch s := res.StatusCode; {
	case s < 400:
		status = http.StatusBadGateway // a redirect status would reach Grafana's page
		to := ""
		if u, err := res.Location(); err == nil {
			to = " to " + u.Scheme + "://" + u.Host
		}
		fix = "The address redirects" + to + ": put the address it redirects to in the data source settings"
	case s == http.StatusUnauthorized:
		fix = "Put a valid Ket API key in the data source settings (the key may be revoked or expired)"
	case s == http.StatusForbidden:
		fix = "Give the key insights:read on the project, plus sql:read and pii:read for KetQL, and allow the Grafana server's address in the key's IP allowlist"
	case s == http.StatusNotFound && p.Code == "":
		fix = "Check the URL: this address has no Ket API"
	case s == http.StatusNotFound:
		fix = "Check the environment ID in the data source settings and that the insight still exists in its project"
	case s == http.StatusTooManyRequests:
		if after := res.Header.Get("Retry-After"); after != "" {
			fix = "Ket's rate limit was reached; try again in " + after + " s, or refresh the dashboard less often"
		} else {
			fix = "Ket's rate limit was reached; refresh the dashboard less often"
		}
	case s >= 500:
		fix = "See Ket's logs"
		if p.RequestID != "" {
			fix += " for request " + p.RequestID
		}
	}

	msg := fmt.Sprintf("Ket: %s (%d", p.Title, res.StatusCode)
	if p.Code != "" {
		msg += " " + p.Code
	}
	msg += ")"
	if fix != "" {
		msg += ". " + fix
	}
	return &ketError{status, msg}
}
