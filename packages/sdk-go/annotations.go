package ket

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"
)

// Annotation is a chart annotation as the API returns it (docs/plan/22 §20).
type Annotation struct {
	ID       string     `json:"id"`
	Text     string     `json:"text"`
	StartsAt time.Time  `json:"starts_at"`
	EndsAt   *time.Time `json:"ends_at"`
	Kind     string     `json:"kind"`
	Source   string     `json:"source"`
	Scope    string     `json:"scope"`
	ScopeID  *string    `json:"scope_id"`
	EnvID    *string    `json:"env_id"`
	Tags     []string   `json:"tags"`
	Color    string     `json:"color"`
	URL      *string    `json:"url"`
	Hidden   bool       `json:"hidden"`
	Visible  bool       `json:"visible"`
}

// AnnotationInput is a new annotation: a moment (At, default now) or a range (EndAt). Env is an env id or slug;
// empty is the key's env, AllEnvs every env of the project.
type AnnotationInput struct {
	Text    string
	At      time.Time
	EndAt   time.Time
	Env     string
	AllEnvs bool
	Scope   string // project (default), dashboard or insight
	ScopeID string // dsh_ or ins_ id
	Tags    []string
	URL     string
}

// AnnotationQuery filters List; zero fields are any.
type AnnotationQuery struct {
	From, To time.Time
	Env      string
	Kinds    []string
	Tags     []string
}

// Annotations writes and reads the chart annotations of the key's project (needs insights:write / insights:read).
type Annotations struct{ c *Client }

// Create adds an annotation, e.g. a deploy marker from CI.
func (a *Annotations) Create(ctx context.Context, in AnnotationInput) (*Annotation, error) {
	body := map[string]any{"text": in.Text}
	if !in.At.IsZero() {
		body["starts_at"] = in.At.UTC().Format(time.RFC3339Nano)
	}
	if !in.EndAt.IsZero() {
		body["ends_at"] = in.EndAt.UTC().Format(time.RFC3339Nano)
	}
	if in.AllEnvs {
		body["env_id"] = nil
	} else if in.Env != "" {
		body["env_id"] = in.Env
	}
	for k, v := range map[string]string{"scope": in.Scope, "scope_id": in.ScopeID, "url": in.URL} {
		if v != "" {
			body[k] = v
		}
	}
	if len(in.Tags) > 0 {
		body["tags"] = in.Tags
	}
	raw, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	var out Annotation
	return &out, a.call(ctx, http.MethodPost, "", raw, &out)
}

// List returns one page of visible annotations overlapping From..To, newest first.
func (a *Annotations) List(ctx context.Context, q AnnotationQuery) ([]Annotation, error) {
	v := url.Values{}
	if !q.From.IsZero() {
		v.Set("from", q.From.UTC().Format(time.RFC3339Nano))
	}
	if !q.To.IsZero() {
		v.Set("to", q.To.UTC().Format(time.RFC3339Nano))
	}
	if q.Env != "" {
		v.Set("env_id", q.Env)
	}
	// arrays go as JSON text (a tag may hold a comma)
	for k, list := range map[string][]string{"kinds": q.Kinds, "tags": q.Tags} {
		if len(list) > 0 {
			j, _ := json.Marshal(list)
			v.Set(k, string(j))
		}
	}
	var out struct {
		Annotations []Annotation `json:"annotations"`
	}
	return out.Annotations, a.call(ctx, http.MethodGet, v.Encode(), nil, &out)
}

func (a *Annotations) call(ctx context.Context, method, query string, body []byte, out any) error {
	ctx, cancel := context.WithTimeout(ctx, a.c.o.Timeout)
	defer cancel()
	u := a.c.host + "/api/v1/projects/current/annotations"
	if query != "" {
		u += "?" + query
	}
	var r io.Reader
	if body != nil {
		r = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, u, r)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+a.c.key)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := a.c.http.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 4<<20))
	if err != nil {
		return err
	}
	if res.StatusCode >= 300 {
		var p struct {
			Title  string `json:"title"`
			Detail string `json:"detail"`
		}
		_ = json.Unmarshal(raw, &p)
		return fmt.Errorf("ket annotations: %d %s", res.StatusCode, cmp.Or(p.Detail, p.Title))
	}
	return json.Unmarshal(raw, out)
}

