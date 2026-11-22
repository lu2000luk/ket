package ket

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"
)

type envelope struct {
	header map[string]any
	crash  crashEvent
	report map[string]any // the client_report item, or nil
}

func parseEnvelope(t *testing.T, b []byte) envelope {
	t.Helper()
	var e envelope
	h, rest, _ := bytes.Cut(b, []byte("\n"))
	if json.Unmarshal(h, &e.header) != nil {
		t.Fatalf("envelope %q", b)
	}
	for i := 0; len(rest) > 0; i++ {
		var ih map[string]any
		line, r, _ := bytes.Cut(rest, []byte("\n"))
		if json.Unmarshal(line, &ih) != nil {
			t.Fatalf("item header %q", line)
		}
		n, _ := ih["length"].(float64)
		if int(n) >= len(r) || r[int(n)] != '\n' {
			t.Fatalf("item %v / %q", ih, r)
		}
		var dst any = &e.report
		if i == 0 {
			if ih["type"] != "ket.crash" {
				t.Fatalf("first item %v", ih)
			}
			dst = &e.crash
		} else if ih["type"] != "client_report" {
			t.Fatalf("item %v", ih)
		}
		if err := json.Unmarshal(r[:int(n)], dst); err != nil {
			t.Fatal(err)
		}
		rest = r[int(n)+1:]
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
	dep := "/home/u/go/pkg/mod/github.com/go-chi/chi/v5@v5.2.0/mux.go"
	for _, c := range []struct {
		pkg, file string
		want      bool
	}{
		{"main", "/src/main.go", true}, {"api", "/src/api.go", true}, {"api/handlers", "/src/h.go", true},
		{"github.com/x/y", "/src/x/y.go", true}, {"net/http", "/go/src/net/http/server.go", false},
		{"apix/y", "/src/y.go", false}, {"encoding/json", "/go/src/encoding/json/x.go", false},
		{"github.com/go-chi/chi/v5", dep, false}, {"github.com/x/y", "/src/vendor/github.com/x/y/y.go", false},
	} {
		if inApp(c.pkg, c.file) != c.want {
			t.Errorf("inApp(%q, %q) = %v", c.pkg, c.file, !c.want)
		}
	}
}

func TestMiddlewareAbortsAfterPartialWrite(t *testing.T) {
	c, h := crashClient(t)
	handler := c.Middleware(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`[{"id":1},`))
		panic("halfway")
	}), nil)
	func() {
		defer func() {
			if recover() != http.ErrAbortHandler {
				t.Fatal("a panic after a write must abort the response")
			}
		}()
		handler.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/list", nil))
	}()
	eventually(t, "the envelope", func() bool { return len(h.on("/i/v1/envelope")) == 1 })
}

func TestCrashExtraFallbackKeepsTheRest(t *testing.T) {
	c, h := crashClient(t)
	c.CaptureException(context.Background(), errors.New("x"),
		CrashOptions{Tags: map[string]string{"t": "1"}, Extra: map[string]any{"bad": math.NaN(), "ok": 1}})
	eventually(t, "the envelope", func() bool { return len(h.on("/i/v1/envelope")) == 1 })
	e := parseEnvelope(t, h.on("/i/v1/envelope")[0].body).crash
	if _, bad := e.Extra["bad"]; bad || e.Release != "api@1.2.3" || e.Tags["t"] != "1" || e.Extra["ok"] != float64(1) {
		t.Fatalf("%+v", e)
	}
}

func rulesFile(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "rules.json")
	if err := os.WriteFile(path, []byte(payloadV1), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestCrashRulesAndClientReport(t *testing.T) {
	h := &fakeHTTP{handle: ok200}
	c := newTest(t, h, newClock(), Options{RulesPath: rulesFile(t), IgnoreErrors: []string{"context canceled"},
		CrashBeforeSend: func(m map[string]any) map[string]any {
			if m["level"] == "warning" {
				return nil
			}
			m["tags"] = map[string]string{"redacted": "yes"}
			return m
		}})
	bg := context.Background()
	c.CaptureException(bg, context.Canceled, CrashOptions{})                // ignored: not counted
	c.CaptureException(bg, errors.New("w"), CrashOptions{Level: "warning"}) // before_send
	c.o.CrashSampleRate = 1e-300
	c.CaptureException(bg, errors.New("s"), CrashOptions{}) // sample_rate
	c.o.CrashSampleRate = 0
	c.CaptureException(bg, errors.New("one"), CrashOptions{})
	eventually(t, "the envelope", func() bool { return len(h.on("/i/v1/envelope")) == 1 })
	c.CaptureException(bg, errors.New("two"), CrashOptions{})
	eventually(t, "two envelopes", func() bool { return len(h.on("/i/v1/envelope")) == 2 })
	reqs := h.on("/i/v1/envelope")
	first, second := parseEnvelope(t, reqs[0].body), parseEnvelope(t, reqs[1].body)
	if first.crash.Exception[0].Value != "one" || first.crash.Tags["redacted"] != "yes" {
		t.Fatalf("first %+v", first.crash)
	}
	got := map[string]float64{}
	des, _ := first.report["discarded_events"].([]any)
	for _, d := range des {
		m := d.(map[string]any)
		got[m["reason"].(string)] = m["quantity"].(float64)
	}
	if len(got) != 2 || got["before_send"] != 1 || got["sample_rate"] != 1 {
		t.Fatalf("client report %v", first.report)
	}
	if second.report != nil {
		t.Fatalf("a delivered report is sent again: %v", second.report)
	}
}

func TestCrashRetriesWithBackoff(t *testing.T) {
	clk := newClock()
	var mu sync.Mutex
	statuses := []int{503, 0, 200} // 0: a network error
	h := &fakeHTTP{handle: func(*rec) *http.Response {
		mu.Lock()
		defer mu.Unlock()
		s := statuses[0]
		if len(statuses) > 1 {
			statuses = statuses[1:]
		}
		if s == 0 {
			return nil
		}
		return resp(s, "")
	}}
	c := newTest(t, h, clk, Options{RulesPath: rulesFile(t)})
	c.CaptureException(context.Background(), errors.New("x"), CrashOptions{})
	eventually(t, "three attempts", func() bool {
		clk.Advance(time.Minute)
		return len(h.on("/i/v1/envelope")) == 3
	})
	reqs := h.on("/i/v1/envelope")
	if parseEnvelope(t, reqs[0].body).crash.EventID != parseEnvelope(t, reqs[2].body).crash.EventID {
		t.Fatal("a retry must resend the same crash")
	}
}
