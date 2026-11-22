package ket

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"ket.dev/go/flags"
)

// payload is a §4.3 rules payload: "on" (local, plan == pro), "size" (enum), "remote" (a server-locality stub).
func payload(version int, onEnabled bool) string {
	return fmt.Sprintf(`{"v":1,"version":%d,"flags":[
{"key":"on","id":"flg_on","fv":%d,"type":"boolean","salt":"s","enabled":%t,"variants":[["off",false],["on",true]],"off":"off",
 "rules":[{"id":"r1","if":["==",["v","user.props.plan"],"pro"],"serve":"on"}],"default":{"serve":"off"},"bucketBy":"user","track":true,"locality":"local"},
{"key":"size","id":"flg_size","fv":1,"type":"enum","enum":["s","m","l"],"salt":"s","enabled":true,"variants":[["m","m"]],"off":"m","default":{"serve":"m"},"locality":"local"},
{"key":"remote","type":"string","fv":2,"locality":"server"}],"sets":{},"regex":{},"segments":{}}`, version, version, onEnabled)
}

var payloadV1 = payload(1, true)

const remoteBody = `{"version":1,"flags":{"remote":{"value":"gold","variant":"g","reason":"TARGETING_MATCH","fv":2,"id":"flg_remote"}}}`

type pipeStream struct {
	w *io.PipeWriter
}

func (p *pipeStream) send(t *testing.T, event, data string) {
	t.Helper()
	if _, err := fmt.Fprintf(p.w, "event: %s\ndata: %s\n\n", event, strings.ReplaceAll(data, "\n", "")); err != nil {
		t.Fatal(err)
	}
}

// flagServer serves the rules (ETag "v<n>"), streams (one pipe each, handed to the test), evaluate and ingest.
func flagServer(t *testing.T, streams chan *pipeStream, rules string) *fakeHTTP {
	var mu sync.Mutex
	cur := rules
	return &fakeHTTP{handle: func(r *rec) *http.Response {
		switch r.path {
		case "/f/v1/rules":
			mu.Lock()
			defer mu.Unlock()
			if r.header.Get("If-None-Match") == `"etag"` {
				return resp(304, "")
			}
			return resp(200, cur, "ETag", `"etag"`)
		case "/f/v1/stream":
			pr, pw := io.Pipe()
			select {
			case streams <- &pipeStream{pw}:
			default: // the test is not watching this one
			}
			return &http.Response{StatusCode: 200, Header: http.Header{}, Body: pr}
		case "/f/v1/evaluate":
			return resp(200, remoteBody)
		}
		return resp(200, `{}`)
	}}
}

var pro = EvalContext{User: &User{AppID: "user-1", Props: map[string]any{"plan": "pro"}}}

func newFlagsClient(t *testing.T, h *fakeHTTP, clk *fakeClock) *Client {
	t.Helper()
	c, err := New("ket_sk_test", Options{Host: host, Transport: h, Clock: clk})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		_ = c.Shutdown(ctx)
	})
	return c
}

func TestFlagsStream(t *testing.T) {
	streams := make(chan *pipeStream, 10)
	h := flagServer(t, streams, payloadV1)
	clk := newClock()
	c := newFlagsClient(t, h, clk)
	ctx := context.Background()
	if err := c.Flags.Ready(ctx); err != nil {
		t.Fatal(err)
	}
	s := <-streams
	if !c.Flags.Bool(ctx, pro, "on", false) || c.Flags.Bool(ctx, EvalContext{User: &User{AppID: "x"}}, "on", true) {
		t.Fatal("local evaluation")
	}
	if c.Flags.Enum(ctx, pro, "size", "s") != "m" || c.Flags.Enum(ctx, pro, "size", "huge") != "huge" {
		t.Fatal("enum")
	}
	if r := c.Flags.Evaluate(ctx, pro, "nope", 7, flags.TypeInteger); r.ErrorCode != flags.ErrFlagNotFound || r.Value != 7 {
		t.Fatalf("%+v", r)
	}
	if got := h.on("/f/v1/stream")[0]; got.query != "since=1" || got.header.Get("Last-Event-ID") != "1" {
		t.Fatalf("stream opened with %q %v", got.query, got.header)
	}

	// a put mid-stream replaces the whole rule set
	s.send(t, "put", payload(2, false))
	eventually(t, "the put", func() bool { return !c.Flags.Bool(ctx, pro, "on", true) })

	// a patch on the current version applies
	s.send(t, "patch", `{"version":3,"base":2,"upsert":[{"key":"on","id":"flg_on","fv":3,"type":"boolean","salt":"s","enabled":true,
"variants":[["off",false],["on",true]],"off":"off","rules":[],"default":{"serve":"on"},"locality":"local"}],"delete":["size"],"sets":{"s9":["a"]},"setsDelete":[]}`)
	eventually(t, "the patch", func() bool { return c.Flags.Bool(ctx, EvalContext{}, "on", false) })
	if r := c.Flags.Evaluate(ctx, pro, "size", "s", ""); r.ErrorCode != flags.ErrFlagNotFound {
		t.Fatalf("deleted flag still served: %+v", r)
	}

	// a patch on another base drops the stream and refetches the rules
	rules := len(h.on("/f/v1/rules"))
	s.send(t, "patch", `{"version":9,"base":8,"upsert":[],"delete":[]}`)
	var s2 *pipeStream
	eventually(t, "refetch and reconnect", func() bool {
		clk.Advance(time.Second)
		select {
		case s2 = <-streams:
			return len(h.on("/f/v1/rules")) > rules
		default:
			return false
		}
	})
	if c.Flags.Bool(ctx, pro, "on", true) != true { // the refetched payload is v1 again
		t.Fatal("refetched rules not applied")
	}

	// the end of a stream reconnects
	s2.w.Close()
	eventually(t, "reconnect after EOF", func() bool {
		clk.Advance(time.Second)
		select {
		case s2 = <-streams:
			return true
		default:
			return false
		}
	})
	// 60 s without data reconnects
	n := len(h.on("/f/v1/stream"))
	eventually(t, "reconnect after idling", func() bool {
		clk.Advance(61 * time.Second)
		return len(h.on("/f/v1/stream")) > n
	})
}

func TestFlagsPollingFallback(t *testing.T) {
	h := &fakeHTTP{handle: func(r *rec) *http.Response {
		if r.path == "/f/v1/rules" {
			if r.header.Get("If-None-Match") == `"etag"` {
				return resp(304, "")
			}
			return resp(200, payloadV1, "ETag", `"etag"`)
		}
		if r.path == "/f/v1/stream" {
			return resp(503, "")
		}
		return resp(200, "{}")
	}}
	clk := newClock()
	newFlagsClient(t, h, clk)
	eventually(t, "a conditional poll after 3 stream failures", func() bool {
		clk.Advance(5 * time.Second)
		for _, r := range h.on("/f/v1/rules") {
			if r.header.Get("If-None-Match") == `"etag"` {
				return len(h.on("/f/v1/stream")) >= 3
			}
		}
		return false
	})
}

func TestFlagsRemoteAndCache(t *testing.T) {
	streams := make(chan *pipeStream, 10)
	h := flagServer(t, streams, payloadV1)
	clk := newClock()
	c := newFlagsClient(t, h, clk)
	ctx := context.Background()
	_ = c.Flags.Ready(ctx)
	s := <-streams
	if c.Flags.String(ctx, pro, "remote", "x") != "gold" || c.Flags.String(ctx, pro, "remote", "x") != "gold" {
		t.Fatal("remote value")
	}
	ev := h.on("/f/v1/evaluate")
	if len(ev) != 1 || !bytes.Contains(ev[0].body, []byte(`"keys":["remote"]`)) || !bytes.Contains(ev[0].body, []byte(`"appId":"user-1"`)) {
		t.Fatalf("%d evaluate calls", len(ev))
	}
	if c.Flags.Int(ctx, pro, "remote", 4) != 4 {
		t.Fatal("type mismatch on a remote value")
	}
	clk.Advance(31 * time.Second) // past the per-context TTL
	c.Flags.String(ctx, pro, "remote", "x")
	if len(h.on("/f/v1/evaluate")) != 2 {
		t.Fatal("cache not expired")
	}
	s.send(t, "patch", `{"version":2,"base":1,"upsert":[{"key":"remote","type":"string","fv":3,"locality":"server"}],"delete":[]}`)
	eventually(t, "invalidation by a patch", func() bool {
		c.Flags.String(ctx, pro, "remote", "x")
		return len(h.on("/f/v1/evaluate")) >= 3
	})
}

func TestFlagsExposuresDeduped(t *testing.T) {
	streams := make(chan *pipeStream, 10)
	h := flagServer(t, streams, payloadV1)
	clk := newClock()
	c := newFlagsClient(t, h, clk)
	ctx := context.Background()
	_ = c.Flags.Ready(ctx)
	for range 3 {
		c.Flags.Bool(ctx, pro, "on", false)
	}
	c.Flags.Bool(ctx, EvalContext{User: &User{AnonymousID: "a-9"}}, "on", false)
	c.Flags.Bool(ctx, EvalContext{}, "on", false) // no distinct id: no exposure
	c.mu.Lock()
	var got []Event
	for _, e := range c.queue {
		if e.Event == "$flag_exposure" {
			got = append(got, e)
		}
	}
	c.mu.Unlock()
	if len(got) != 2 {
		t.Fatalf("%d exposures", len(got))
	}
	p, _ := got[0].Properties.MarshalJSON()
	want := `{"$flag":"on","$flag_id":"flg_on","$variant":"on","$reason":"TARGETING_MATCH","$rule_id":"r1","$flag_version":1,"$unit":"user-1","$eval_source":"local"}`
	if string(p) != want || got[0].AppUserID != "user-1" {
		t.Fatalf("%s", p)
	}
	t0 := clk.Now()
	if !c.Flags.firstExposure("k", t0) || c.Flags.firstExposure("k", t0.Add(59*time.Minute)) || !c.Flags.firstExposure("k", t0.Add(time.Hour)) {
		t.Fatal("the dedupe window is not 1 h")
	}
}

func TestFlagsNotReadyAndRulesPath(t *testing.T) {
	h := &fakeHTTP{handle: func(*rec) *http.Response { return resp(500, "") }}
	c := newFlagsClient(t, h, newClock())
	if r := c.Flags.Evaluate(context.Background(), pro, "on", true, flags.TypeBoolean); r.Value != true || r.ErrorCode != ErrNotReady {
		t.Fatalf("%+v", r)
	}

	path := filepath.Join(t.TempDir(), "rules.json")
	if err := os.WriteFile(path, []byte(payloadV1), 0o600); err != nil {
		t.Fatal(err)
	}
	h2 := &fakeHTTP{handle: ok200}
	c2 := newTest(t, h2, newClock(), Options{RulesPath: path})
	ctx := context.Background()
	if err := c2.Flags.Ready(ctx); err != nil || !c2.Flags.Bool(ctx, pro, "on", false) {
		t.Fatal("rules file not loaded")
	}
	if r := c2.Flags.Evaluate(ctx, pro, "remote", "d", ""); r.ErrorCode != flags.ErrNeedsRemote || r.Value != "d" {
		t.Fatalf("%+v", r)
	}
	if len(h2.on("/f/v1/rules"))+len(h2.on("/f/v1/stream"))+len(h2.on("/f/v1/evaluate")) != 0 {
		t.Fatal("offline client used the network")
	}
	nan := EvalContext{User: &User{AppID: "user-1", Props: map[string]any{"plan": "pro", "ratio": math.NaN()}}}
	if r := c2.Flags.Evaluate(ctx, nan, "on", false, flags.TypeBoolean); r.ErrorCode != ErrInvalidContext || r.Value != false {
		t.Fatalf("a context that cannot be encoded: %+v", r)
	}
}

// hangingStream never answers the stream request (a silent proxy) until its context ends.
type hangingStream struct {
	*fakeHTTP
	mu    sync.Mutex
	tries int
}

func (h *hangingStream) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.Path != "/f/v1/stream" {
		return h.fakeHTTP.RoundTrip(req)
	}
	h.mu.Lock()
	h.tries++
	h.mu.Unlock()
	<-req.Context().Done()
	return nil, req.Context().Err()
}

func TestFlagsStreamHeaderTimeout(t *testing.T) {
	h := &hangingStream{fakeHTTP: flagServer(t, make(chan *pipeStream), payloadV1)}
	clk := newClock()
	c, err := New("ket_sk_test", Options{Host: host, Transport: h, Clock: clk})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		_ = c.Shutdown(ctx)
	}()
	eventually(t, "a retry after an unanswered stream", func() bool {
		clk.Advance(streamIdle)
		h.mu.Lock()
		defer h.mu.Unlock()
		return h.tries >= 2
	})
}

func TestFlagsRemoteFetchBeforeClearIsNotCached(t *testing.T) {
	streams := make(chan *pipeStream, 10)
	base := flagServer(t, streams, payloadV1)
	release, seen := make(chan struct{}), make(chan struct{}, 1)
	h := &fakeHTTP{handle: func(r *rec) *http.Response {
		if r.path == "/f/v1/evaluate" {
			select {
			case seen <- struct{}{}:
			default:
			}
			<-release
		}
		return base.handle(r)
	}}
	c := newFlagsClient(t, h, newClock())
	ctx := context.Background()
	_ = c.Flags.Ready(ctx)
	done := make(chan string)
	go func() { done <- c.Flags.String(ctx, pro, "remote", "x") }()
	<-seen
	c.Flags.clearCache() // rules changed while the fetch was in flight
	close(release)
	if v := <-done; v != "gold" {
		t.Fatalf("value %q", v)
	}
	c.Flags.String(ctx, pro, "remote", "x")
	if n := len(h.on("/f/v1/evaluate")); n != 2 {
		t.Fatalf("%d evaluate calls: the pre-clear result was cached", n)
	}
}

// OD-49: an archived flag keeps evaluating its frozen rules with reason STATIC while it is in the payload; once Ket
// drops it (30 days after archiving) every read gets the caller's default, and flags.restore brings it back.
func TestFlagsArchivedFlag(t *testing.T) {
	old := func(archived bool) string {
		return fmt.Sprintf(`{"key":"old","id":"flg_old","fv":3,"type":"string","salt":"s","enabled":true,
"variants":[["a","A"],["b","B"]],"off":"a","rules":[{"id":"r1","if":["==",["v","user.props.plan"],"pro"],"serve":"b"}],
"default":{"serve":"a"},"bucketBy":"user","track":true,"locality":"local","archived":%t}`, archived)
	}
	streams := make(chan *pipeStream, 10)
	h := flagServer(t, streams, `{"v":1,"version":1,"flags":[`+old(true)+`],"sets":{},"regex":{},"segments":{}}`)
	c := newFlagsClient(t, h, newClock())
	ctx := context.Background()
	if err := c.Flags.Ready(ctx); err != nil {
		t.Fatal(err)
	}
	s := <-streams
	r := c.Flags.Evaluate(ctx, pro, "old", "z", flags.TypeString)
	if r.Value != "B" || r.Variant != "b" || r.Reason != flags.ReasonStatic || r.RuleID != "r1" {
		t.Fatalf("archived, pro: %+v", r)
	}
	if r := c.Flags.Evaluate(ctx, EvalContext{User: &User{AppID: "x"}}, "old", "z", ""); r.Value != "A" || r.Reason != flags.ReasonStatic {
		t.Fatalf("archived, default: %+v", r)
	}

	s.send(t, "patch", `{"version":2,"base":1,"upsert":[],"delete":["old"]}`)
	eventually(t, "the archive end", func() bool { return c.Flags.String(ctx, pro, "old", "mine") == "mine" })
	if r := c.Flags.Evaluate(ctx, pro, "old", "z", ""); r.ErrorCode != flags.ErrFlagNotFound || r.Value != "z" {
		t.Fatalf("after the 30 days: %+v", r)
	}

	s.send(t, "patch", `{"version":3,"base":2,"upsert":[`+old(false)+`],"delete":[]}`)
	eventually(t, "the restore", func() bool {
		return c.Flags.Evaluate(ctx, pro, "old", "z", "").Reason == flags.ReasonTargetingMatch
	})
}
