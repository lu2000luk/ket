package ket

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"testing"
	"time"
)

func TestAnnotationsCreateAndList(t *testing.T) {
	row := `{"id":"ann_1","text":"Deployed","starts_at":"2026-12-01T10:00:00Z","ends_at":null,"tags":["ci"]}`
	h := &fakeHTTP{handle: func(r *rec) *http.Response {
		if r.method == http.MethodPost {
			return resp(201, row)
		}
		return resp(200, `{"annotations":[`+row+`],"next":null}`)
	}}
	c := newTest(t, h, newClock(), Options{})
	ctx := context.Background()

	a, err := c.Annotations.Create(ctx, AnnotationInput{Text: "Deployed", At: time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC), AllEnvs: true, Tags: []string{"ci"}})
	if err != nil || a.ID != "ann_1" || a.Tags[0] != "ci" {
		t.Fatalf("create: %+v %v", a, err)
	}
	posts := h.on("/api/v1/projects/current/annotations")
	if len(posts) != 1 || posts[0].header.Get("Authorization") != "Bearer ket_sk_test" {
		t.Fatalf("post: %+v", posts)
	}
	var body map[string]any
	_ = json.Unmarshal(posts[0].body, &body)
	if body["starts_at"] != "2026-12-01T10:00:00Z" || body["env_id"] != nil || len(body) != 4 {
		t.Fatalf("body: %v", body)
	}

	list, err := c.Annotations.List(ctx, AnnotationQuery{Env: "production", Tags: []string{"a,b"}})
	if err != nil || len(list) != 1 {
		t.Fatalf("list: %v %v", list, err)
	}
	q, _ := url.ParseQuery(h.on("/api/v1/projects/current/annotations")[1].query)
	if q.Get("env_id") != "production" || q.Get("tags") != `["a,b"]` {
		t.Fatalf("query: %v", q)
	}
}

func TestAnnotationsError(t *testing.T) {
	h := &fakeHTTP{handle: func(*rec) *http.Response { return resp(403, `{"detail":"missing insights:write"}`) }}
	c := newTest(t, h, newClock(), Options{})
	if _, err := c.Annotations.Create(context.Background(), AnnotationInput{Text: "x"}); err == nil || err.Error() != "ket annotations: 403 missing insights:write" {
		t.Fatalf("err: %v", err)
	}
}
