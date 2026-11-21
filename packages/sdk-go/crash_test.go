package ket

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

type envelope struct {
	header, itemHeader map[string]any
	crash              crashEvent
}

func parseEnvelope(t *testing.T, b []byte) envelope {
	t.Helper()
	var e envelope
	h, rest, _ := bytes.Cut(b, []byte("\n"))
	ih, rest, _ := bytes.Cut(rest, []byte("\n"))
	if json.Unmarshal(h, &e.header) != nil || json.Unmarshal(ih, &e.itemHeader) != nil {
		t.Fatalf("envelope %q", b)
	}
	n, _ := e.itemHeader["length"].(float64)
	if int(n) > len(rest) || e.itemHeader["type"] != "ket.crash" || string(rest[int(n):]) != "\n" {
		t.Fatalf("item %v / %q", e.itemHeader, rest)
	}
	if err := json.Unmarshal(rest[:int(n)], &e.crash); err != nil {
		t.Fatal(err)
	}
	return e
}

func crashClient(t *testing.T) (*Client, *fakeHTTP) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "rules.json")
	if err := os.WriteFile(path, []byte(payloadV1), 0o600); err != nil {
		t.Fatal(err)
	}
	h := &fakeHTTP{handle: ok200}
	return newTest(t, h, newClock(), Options{RulesPath: path, Release: "api@1.2.3", Environment: "production"}), h
}

const session = "019aa0f1-2c3d-7e4f-8a5b-6c7d8e9fa0b1"

func TestMiddlewareReportsPanics(t *testing.T) {
	c, h := crashClient(t)
	base := errors.New("db down")
	handler := c.Middleware(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c.Flags.Bool(r.Context(), pro, "on", false)
		c.CaptureCtx(r.Context(), Capture{Event: "checkout"})
		panic(fmt.Errorf("checkout: %w", base))
	}), func(r *http.Request) Identity {
		return Identity{DistinctID: "user-1", SessionID: session}
	})
	rr := httptest.NewRecorder()
	handler.ServeHTTP(rr, httptest.NewRequest("POST", "/cart?token=x", nil))
	if rr.Code != 500 {
		t.Fatalf("status %d", rr.Code)
	}
	eventually(t, "the envelope", func() bool { return len(h.on("/i/v1/envelope")) == 1 })
	r := h.on("/i/v1/envelope")[0]
	if r.header.Get("Content-Type") != envelopeType || r.header.Get("Authorization") != "Bearer ket_sk_test" {
		t.Fatalf("headers %v", r.header)
	}
	e := parseEnvelope(t, r.body).crash
	if e.Platform != "go" || e.Level != "fatal" || e.Handled || e.Release != "api@1.2.3" || e.Environment != "production" {
		t.Fatalf("%+v", e)
	}
	if len(e.Exception) != 2 || e.Exception[0].Value != "db down" || e.Exception[1].Value != "checkout: db down" ||
		e.Exception[1].Mechanism["handled"] != false || e.Exception[1].Stack == nil {
		t.Fatalf("exceptions %+v", e.Exception)
	}
	frames := e.Exception[1].Stack.Frames
	last := frames[len(frames)-1]
	if !last.InApp || last.Lineno == 0 || !bytes.Contains([]byte(last.Function), []byte("TestMiddlewareReportsPanics")) {
		t.Fatalf("crashing frame %+v", last)
	}
	if e.User["app_user_id"] != "user-1" || e.SessionID != session || e.Request.URL != "/cart" {
		t.Fatalf("user %v session %q request %+v", e.User, e.SessionID, e.Request)
	}
	af, _ := e.Extra["$active_flags"].(map[string]any)
	if af["on"] != "on" {
		t.Fatalf("active flags %v", e.Extra)
	}
	// CaptureCtx took the request's user and session
	c.mu.Lock()
	defer c.mu.Unlock()
	found := false
	for _, ev := range c.queue {
		found = found || (ev.Event == "checkout" && ev.AppUserID == "user-1" && ev.SessionID == session)
	}
	if !found {
		t.Fatal("CaptureCtx lost the request identity")
	}
}

func TestMiddlewarePassesAbort(t *testing.T) {
	c, _ := crashClient(t)
	handler := c.Middleware(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { panic(http.ErrAbortHandler) }), nil)
	defer func() {
		if recover() != http.ErrAbortHandler {
			t.Fatal("ErrAbortHandler was swallowed")
		}
	}()
	handler.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil))
}

func TestCaptureExceptionAndRecover(t *testing.T) {
	c, h := crashClient(t)
	c.CaptureException(context.Background(), errors.Join(errors.New("a"), errors.New("b")), CrashOptions{Tags: map[string]string{"route": "/x"}})
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer c.Recover(context.Background())
		panic("boom " + strconv.Itoa(1))
	}()
	<-done
	eventually(t, "two envelopes", func() bool { return len(h.on("/i/v1/envelope")) == 2 })
	var handled, recovered crashEvent
	for _, r := range h.on("/i/v1/envelope") {
		e := parseEnvelope(t, r.body).crash
		if e.Handled {
			handled = e
		} else {
			recovered = e
		}
	}
	if len(handled.Exception) != 3 || handled.Level != "error" || handled.Tags["route"] != "/x" {
		t.Fatalf("handled %+v", handled)
	}
	if len(recovered.Exception) != 1 || recovered.Exception[0].Value != "boom 1" || recovered.Exception[0].Type != "panic" {
		t.Fatalf("recovered %+v", recovered)
	}
}

func TestCrashUserOnlyNonEmptyIDs(t *testing.T) {
	c, h := crashClient(t)
	boom := http.HandlerFunc(func(http.ResponseWriter, *http.Request) { panic("boom") })
	c.Middleware(boom, nil).ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil))
	c.Middleware(boom, func(*http.Request) Identity { return Identity{AnonymousID: "anon-1"} }).
		ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil))
	eventually(t, "two envelopes", func() bool { return len(h.on("/i/v1/envelope")) == 2 })
	var users []map[string]string
	for _, r := range h.on("/i/v1/envelope") {
		users = append(users, parseEnvelope(t, r.body).crash.User)
	}
	if users[0] != nil || len(users[1]) != 1 || users[1]["anonymous_id"] != "anon-1" {
		t.Fatalf("users %v", users)
	}
}

func TestMiddlewareKeepsFlusherAndHijacker(t *testing.T) {
	c, _ := crashClient(t)
	rr := httptest.NewRecorder()
	c.Middleware(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if _, ok := w.(http.Hijacker); !ok {
			t.Error("not a Hijacker")
		}
		f, ok := w.(http.Flusher)
		if !ok {
			t.Fatal("not a Flusher")
		}
		f.Flush()
	}), nil).ServeHTTP(rr, httptest.NewRequest("GET", "/", nil))
	if !rr.Flushed {
		t.Fatal("Flush did not reach the underlying writer")
	}
}

func TestInApp(t *testing.T) {
	defer func(m string) { mainModule = m }(mainModule)
	mainModule = "api"
	for pkg, want := range map[string]bool{
		"main": true, "api": true, "api/handlers": true, "github.com/x/y": true,
		"net/http": false, "apix/y": false, "encoding/json": false,
	} {
		if inApp(pkg) != want {
			t.Errorf("inApp(%q) = %v", pkg, !want)
		}
	}
}
