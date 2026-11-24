package ket

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"ket.dev/go/wire"
)

const host = "https://ket.test"

func newTest(t *testing.T, h *fakeHTTP, clk *fakeClock, o Options) *Client {
	t.Helper()
	o.Host, o.Transport, o.Clock = host+"/", h, clk
	if o.RulesPath == "" && !o.DisableFlags {
		o.DisableFlags = true
	}
	c, err := New("ket_sk_test", o)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithCancel(context.Background())
		cancel() // drain without waiting out backoffs
		_ = c.Shutdown(ctx)
	})
	return c
}

func ok200(*rec) *http.Response { return resp(200, `{"accepted":1}`) }

// script answers the batch requests with the given statuses in order (then 200), recording every frame.
func script(statuses ...int) *fakeHTTP {
	var mu sync.Mutex
	i := 0
	return &fakeHTTP{handle: func(r *rec) *http.Response {
		mu.Lock()
		defer mu.Unlock()
		if i >= len(statuses) {
			return resp(200, `{}`)
		}
		s := statuses[i]
		i++
		switch s {
		case 0:
			return nil
		case 400:
			return resp(400, `{"code":"invalid_frame"}`)
		case 429:
			return resp(429, ``, "Retry-After", "120")
		}
		return resp(s, ``)
	}}
}

func flush(t *testing.T, c *Client) {
	t.Helper()
	if err := c.Flush(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func batchID(f []byte) string {
	var b [16]byte
	copy(b[:], f[8:24])
	return wire.UUIDString(b)
}

func count(f []byte) int { return int(binary.LittleEndian.Uint16(f[6:8])) }

func TestNewValidates(t *testing.T) {
	if _, err := New("ket_pk_x", Options{Host: host}); err == nil {
		t.Fatal("a pk was accepted")
	}
	if _, err := New("ket_sk_x", Options{}); err == nil {
		t.Fatal("no host was accepted")
	}
}

func TestCaptureIdentifyAliasGroup(t *testing.T) {
	h := &fakeHTTP{handle: ok200}
	clk := newClock()
	c := newTest(t, h, clk, Options{})
	c.Capture(Capture{Event: "signup", DistinctID: "u1", Properties: map[string]any{"seats": 3, "plan": "pro"},
		Unset: []string{"old"}, Groups: map[string]string{"company": "acme"}})
	c.Identify(Identify{DistinctID: "u1", AnonymousID: "a1", Set: map[string]any{"name": "Ada"}})
	c.Alias(Alias{DistinctID: "u2", PreviousID: "u1"})
	c.Group(Group{DistinctID: "u1", GroupType: "company", GroupKey: "acme", Properties: map[string]any{"seats": 12}})
	flush(t, c)
	rs := h.on("/i/v1/batch")
	if len(rs) != 1 {
		t.Fatalf("%d batch requests", len(rs))
	}
	r := rs[0]
	if r.header.Get("Authorization") != "Bearer ket_sk_test" || r.header.Get("Content-Type") != kpkType {
		t.Fatalf("headers %v", r.header)
	}
	f := r.body
	if string(f[:4]) != "KPK\x01" || f[4] != 0 || f[5] != 0 || count(f) != 4 {
		t.Fatalf("header % x", f[:36])
	}
	ts := clk.Now().UnixMilli()
	lib := Props{{Key: "$lib", Value: "ket-go"}, {Key: "$lib_version", Value: Version}}
	want := []Event{
		{Event: "signup", TS: ts, AppUserID: "u1", Context: lib, Properties: Props{{Key: "plan", Value: "pro"}, {Key: "seats", Value: 3}},
			Unset: []string{"old"}, Groups: wire.Groups{{"company", "acme"}}},
		{Event: "$identify", TS: ts, AppUserID: "u1", AnonymousID: "a1", Context: lib, Properties: Props{}, Set: Props{{Key: "name", Value: "Ada"}}},
		{Event: "$create_alias", TS: ts, AppUserID: "u2", Context: lib, Properties: Props{{Key: "$previous_id", Value: "u1"}}},
		{Event: "$groupidentify", TS: ts, AppUserID: "u1", Context: lib,
			Properties: Props{{Key: "$group_type", Value: "company"}, {Key: "$group_key", Value: "acme"}}, Set: Props{{Key: "seats", Value: 12}}},
	}
	body, _ := wire.EncodeBody(wire.Batch{Events: want}, nil)
	if !bytes.Equal(f[36:], body) {
		t.Fatalf("body differs:\n got %x\nwant %x", f[36:], body)
	}
}

func TestConsent(t *testing.T) {
	h := &fakeHTTP{handle: ok200}
	clk := newClock()
	c := newTest(t, h, clk, Options{})
	c.SetConsent(SetConsent{DistinctID: "u1", Purposes: map[string]bool{"analytics": true, "marketing": false},
		PolicyVersion: "3", Source: "settings"})
	c.Capture(Capture{Event: "a", DistinctID: "u1", Consent: map[string]bool{"analytics": true, "personalization": true}})
	c.Capture(Capture{Event: "b", DistinctID: "u1"})
	flush(t, c)
	rs := h.on("/i/v1/batch")
	if len(rs) != 1 {
		t.Fatalf("%d batch requests", len(rs))
	}
	ts := clk.Now().UnixMilli()
	lib := Props{{Key: "$lib", Value: "ket-go"}, {Key: "$lib_version", Value: Version}}
	states := map[string]any{"analytics": "granted", "marketing": "denied", "personalization": "denied",
		"replay": "denied", "ai_logging": "denied"}
	want := []Event{
		{Event: "$consent", TS: ts, AppUserID: "u1", Context: lib, Consent: 0x4001,
			Properties: wire.SortedProps(map[string]any{"purposes": states, "policy_version": "3", "source": "settings"})},
		{Event: "a", TS: ts, AppUserID: "u1", Context: lib, Consent: 0x4005, Properties: Props{}},
		{Event: "b", TS: ts, AppUserID: "u1", Context: lib, Properties: Props{}},
	}
	body, _ := wire.EncodeBody(wire.Batch{Events: want}, nil)
	if !bytes.Equal(rs[0].body[36:], body) {
		t.Fatalf("body differs:\n got %x\nwant %x", rs[0].body[36:], body)
	}
	if ConsentBits(nil) != 0 || ConsentBits(map[string]bool{}) != 0x4000 {
		t.Fatal("ConsentBits")
	}
}

func TestLimitsAndBeforeSend(t *testing.T) {
	h := &fakeHTTP{handle: ok200}
	c := newTest(t, h, newClock(), Options{BeforeSend: func(e *Event) *Event {
		if e.Event == "secret" {
			return nil
		}
		e.Properties = append(e.Properties, wire.Prop{Key: "redacted", Value: true})
		return e
	}})
	c.Capture(Capture{Event: "secret", DistinctID: "u"})
	c.Capture(Capture{Event: "", DistinctID: "u"})                      // bad name: dropped and counted
	c.Capture(Capture{Event: "x"})                                      // no distinct id
	c.Capture(Capture{Event: "x", DistinctID: "u", UUID: "not-a-uuid"}) // malformed uuid
	type point struct{ X, Y int }
	c.Capture(Capture{Event: "ok", DistinctID: "u", Properties: map[string]any{
		strings.Repeat("k", 201): 1, "f": func() {}, "p": point{1, 2}, "big": strings.Repeat("é", 40000),
	}})
	c.mu.Lock()
	n, dropped := len(c.queue), c.counters.dropped
	var e Event
	if n > 0 {
		e = c.queue[0]
	}
	c.mu.Unlock()
	if n != 1 || dropped != 3 {
		t.Fatalf("queue %d dropped %d", n, dropped)
	}
	got, _ := json.Marshal(e.Properties)
	if !strings.Contains(string(got), `"p":{"X":1,"Y":2}`) || !strings.Contains(string(got), `"redacted":true`) ||
		strings.Contains(string(got), `"f"`) || strings.Contains(string(got), "kkkk") {
		t.Fatalf("properties %s", got)
	}
	if s := e.Properties[0].Value.(string); len(s) > maxStr {
		t.Fatalf("string not truncated: %d", len(s))
	}
}

func TestRetryThenSuccessIsByteIdentical(t *testing.T) {
	h := script(503)
	clk := newClock()
	c := newTest(t, h, clk, Options{})
	c.Capture(Capture{Event: "e", DistinctID: "u"})
	flush(t, c)
	flush(t, c) // still in backoff: nothing sent
	if n := len(h.on("/i/v1/batch")); n != 1 {
		t.Fatalf("%d requests during backoff", n)
	}
	clk.Advance(time.Second) // the first backoff is at most 1 s
	flush(t, c)
	rs := h.on("/i/v1/batch")
	if len(rs) != 2 {
		t.Fatalf("%d requests", len(rs))
	}
	a, b := rs[0].body, rs[1].body
	if a[5]&4 != 0 || b[5]&4 == 0 || !bytes.Equal(a[6:24], b[6:24]) || !bytes.Equal(a[32:], b[32:]) || bytes.Equal(a[24:32], b[24:32]) {
		t.Fatalf("retry is not the same frame with RETRY and a new sent_at:\n%x\n%x", a, b)
	}
	// the retry count goes in the next frame's SDK_STATS, once
	c.Capture(Capture{Event: "e2", DistinctID: "u"})
	flush(t, c)
	rs = h.on("/i/v1/batch")
	if !bytes.Contains(rs[2].body, []byte("retries")) || c.counters.retries != 0 {
		t.Fatal("SDK_STATS retries not sent or not reset")
	}
}

func TestResponseTable(t *testing.T) {
	for _, tc := range []struct {
		name     string
		statuses []int
		advance  time.Duration // between the first and the second flush
		requests int           // batch requests after the second flush
		dropped  int
	}{
		{"404 retries", []int{404}, time.Second, 2, 0},
		{"408 retries", []int{408}, time.Second, 2, 0},
		{"421 retries", []int{421}, time.Second, 2, 0},
		{"500 retries", []int{500}, time.Second, 2, 0},
		{"network error retries", []int{0}, time.Second, 2, 0},
		{"429 honors Retry-After (not yet)", []int{429}, 119 * time.Second, 1, 0},
		{"429 honors Retry-After", []int{429}, 120 * time.Second, 2, 0},
		{"400 drops", []int{400}, time.Second, 1, 1},
		{"422 drops", []int{422}, time.Second, 1, 1},
		{"401 pauses for 1 h", []int{401}, 59 * time.Minute, 1, 0},
		{"401 resumes after 1 h", []int{401}, time.Hour, 2, 0},
		{"403 pauses", []int{403}, 59 * time.Minute, 1, 0},
		{"413 on one event drops it", []int{413}, time.Second, 1, 1},
		{"retry until 7 days, then drop", []int{503, 503, 503}, 8 * 24 * time.Hour, 1, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := script(tc.statuses...)
			clk := newClock()
			c := newTest(t, h, clk, Options{})
			c.Capture(Capture{Event: "e", DistinctID: "u"})
			flush(t, c)
			clk.Advance(tc.advance)
			flush(t, c)
			if n := len(h.on("/i/v1/batch")); n != tc.requests {
				t.Fatalf("%d requests, want %d", n, tc.requests)
			}
			c.mu.Lock()
			d := c.counters.dropped
			c.mu.Unlock()
			if d != tc.dropped {
				t.Fatalf("dropped %d, want %d", d, tc.dropped)
			}
		})
	}
}

func TestSplitOn413(t *testing.T) {
	h := script(413)
	c := newTest(t, h, newClock(), Options{})
	c.Capture(Capture{Event: "a", DistinctID: "u"})
	c.Capture(Capture{Event: "b", DistinctID: "u"})
	flush(t, c)
	rs := h.on("/i/v1/batch")
	if len(rs) != 3 || count(rs[0].body) != 2 || count(rs[1].body) != 1 || count(rs[2].body) != 1 {
		t.Fatalf("%d requests", len(rs))
	}
	orig := batchID(rs[0].body)
	if batchID(rs[1].body) == orig || batchID(rs[2].body) == orig || batchID(rs[1].body) == batchID(rs[2].body) {
		t.Fatal("halves must get new batch ids")
	}
	// each half carries its event's derived uuid explicitly, so dedup holds
	for i, r := range rs[1:] {
		u, _ := wire.DeriveUUID(newClock().Now().UnixMilli(), orig, i)
		b, _ := wire.UUIDBytes(u)
		if !bytes.Contains(r.body, b[:]) {
			t.Fatalf("half %d lacks the derived uuid %s", i, u)
		}
	}
}

func TestReencodeOn415(t *testing.T) {
	h := script(415, 415, 415)
	c := newTest(t, h, newClock(), Options{})
	c.Capture(Capture{Event: "big", DistinctID: "u", Properties: map[string]any{"text": strings.Repeat("lorem ipsum ", 600)}})
	flush(t, c)
	rs := h.on("/i/v1/batch")
	if len(rs) != 3 {
		t.Fatalf("%d requests", len(rs))
	}
	for i, codec := range []wire.Codec{wire.CodecZstd, wire.CodecDeflateRaw, wire.CodecNone} {
		if wire.Codec(rs[i].body[4]) != codec || batchID(rs[i].body) != batchID(rs[0].body) {
			t.Fatalf("request %d: codec %d", i, rs[i].body[4])
		}
	}
	if c.counters.dropped != 1 {
		t.Fatal("a 415 on codec 0 must drop the batch")
	}
}

func TestJSONFallback(t *testing.T) {
	first := true
	h := &fakeHTTP{handle: func(*rec) *http.Response {
		if first {
			first = false
			return resp(400, `{"code":"unsupported_wire_version"}`)
		}
		return resp(200, `{}`)
	}}
	c := newTest(t, h, newClock(), Options{})
	c.Capture(Capture{Event: "e", DistinctID: "u"})
	flush(t, c)
	rs := h.on("/i/v1/batch")
	if len(rs) != 2 || rs[1].header.Get("Content-Type") != "application/json" {
		t.Fatalf("%d requests", len(rs))
	}
	var b struct {
		BatchID string `json:"batch_id"`
		Events  []struct {
			UUID string `json:"uuid"`
		} `json:"events"`
	}
	if err := json.Unmarshal(rs[1].body, &b); err != nil {
		t.Fatal(err)
	}
	u, _ := wire.DeriveUUID(newClock().Now().UnixMilli(), b.BatchID, 0)
	if b.BatchID != batchID(rs[0].body) || len(b.Events) != 1 || b.Events[0].UUID != u {
		t.Fatalf("json body %s", rs[1].body)
	}
}

func TestQueueOverflowAndStats(t *testing.T) {
	h := &fakeHTTP{handle: ok200}
	c := newTest(t, h, newClock(), Options{MaxQueue: 3})
	for i := range 5 {
		c.Capture(Capture{Event: "e", DistinctID: "u", Properties: map[string]any{"i": i}})
	}
	c.mu.Lock()
	n, d := len(c.queue), c.counters.dropped
	first := c.queue[0].Properties[0].Value
	c.mu.Unlock()
	if n != 3 || d != 2 || first != int64(2) {
		t.Fatalf("queue %d dropped %d first %v", n, d, first)
	}
	flush(t, c)
	f := h.on("/i/v1/batch")[0].body
	if !bytes.Contains(f, []byte("dropped")) || !bytes.Contains(f, []byte("queue_len")) || c.counters.dropped != 0 {
		t.Fatal("SDK_STATS dropped not sent")
	}
}

func TestBatchTriggers(t *testing.T) {
	h := &fakeHTTP{handle: ok200}
	clk := newClock()
	c := newTest(t, h, clk, Options{FlushAt: 2})
	c.Capture(Capture{Event: "a", DistinctID: "u"})
	c.Capture(Capture{Event: "b", DistinctID: "u"})
	eventually(t, "a send at FlushAt", func() bool { return len(h.on("/i/v1/batch")) == 1 })
	c.Capture(Capture{Event: "c", DistinctID: "u"})
	eventually(t, "a send after the interval", func() bool {
		clk.Advance(time.Second)
		return len(h.on("/i/v1/batch")) == 2
	})
}

func TestConcurrentCaptureAndShutdownDrains(t *testing.T) {
	h := &fakeHTTP{handle: ok200}
	c := newTest(t, h, newClock(), Options{})
	var wg sync.WaitGroup
	for g := range 20 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range 100 {
				c.Capture(Capture{Event: "e", DistinctID: "u", Properties: map[string]any{"g": g, "i": i}})
			}
		}()
	}
	wg.Wait()
	if err := c.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	total := 0
	for _, r := range h.on("/i/v1/batch") {
		total += count(r.body)
	}
	if total != 2000 {
		t.Fatalf("%d events delivered", total)
	}
	c.Capture(Capture{Event: "late", DistinctID: "u"})
	if len(c.queue) != 0 {
		t.Fatal("an event after Shutdown was queued")
	}
}

func TestShutdownReportsUndelivered(t *testing.T) {
	h := script(503, 503, 503, 503)
	c := newTest(t, h, newClock(), Options{})
	c.Capture(Capture{Event: "e", DistinctID: "u"})
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := c.Shutdown(ctx); err == nil {
		t.Fatal("undelivered events not reported")
	}
}

func TestNoGoroutineLeak(t *testing.T) {
	before := runtime.NumGoroutine()
	streams := make(chan *pipeStream, 10)
	h := flagServer(t, streams, payloadV1)
	c, err := New("ket_sk_test", Options{Host: host, Transport: h, Clock: newClock()})
	if err != nil {
		t.Fatal(err)
	}
	<-streams // the stream is open and blocked on its body
	c.Capture(Capture{Event: "e", DistinctID: "u"})
	if err := c.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	eventually(t, "goroutines to exit", func() bool { return runtime.NumGoroutine() <= before })
}

func TestMintUserTokenGolden(t *testing.T) {
	// the literal server/test/ket/user_token_golden_test.exs verifies
	const golden = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtpZF9nb2xkZW4ifQ." +
		"eyJzdWIiOiJ1c2VyXzQyIiwiZW52IjoiZW52X2dvbGRlbiIsImlhdCI6MTc5NTE2ODgwMCwiZXhwIjoxNzk1MTcyNDAwLCJraWQiOiJraWRfZ29sZGVuIn0." +
		"VenI7eL8xPm6_a8-IRXLSwtF0g4vcK8XPhmKg94vRSQ"
	s := IdentitySecret{Env: "env_golden", Kid: "kid_golden", Secret: "ket_idsec_golden_0123456789abcdef"}
	o := MintOptions{TTL: time.Hour, Now: time.Unix(1_795_168_800, 0)}
	tok, err := MintUserToken(s, "user_42", o)
	if err != nil || tok != golden {
		t.Fatalf("%v\n%s", err, tok)
	}
	c := newTest(t, &fakeHTTP{handle: ok200}, newClock(), Options{IdentitySecret: &s})
	if tok, _ := c.MintUserToken("user_42", o); tok != golden {
		t.Fatal(tok)
	}
	for _, bad := range []MintOptions{{TTL: 7*24*time.Hour + time.Second}, {TTL: time.Millisecond}} {
		if _, err := MintUserToken(s, "u", bad); err == nil {
			t.Fatalf("ttl %v accepted", bad.TTL)
		}
	}
	if _, err := MintUserToken(s, "", MintOptions{}); err == nil {
		t.Fatal("empty user accepted")
	}
	if jsonStr("a\"\\\n\x01é ") != `"a\"\\\n\u0001é`+" "+`"` {
		t.Fatal(jsonStr("a\"\\\n\x01é "))
	}
}

func TestSecondShutdownWaitsForTheFirst(t *testing.T) {
	release := make(chan struct{})
	seen := make(chan struct{}, 1)
	h := &fakeHTTP{handle: func(r *rec) *http.Response {
		select {
		case seen <- struct{}{}:
		default:
		}
		<-release
		return ok200(r)
	}}
	c := newTest(t, h, newClock(), Options{})
	c.Capture(Capture{Event: "e", DistinctID: "u"})
	first := make(chan error, 1)
	go func() { first <- c.Shutdown(context.Background()) }()
	<-seen // the first Shutdown's batch is in flight
	cancelled, cancel := context.WithCancel(context.Background())
	cancel()
	second := make(chan error, 1)
	go func() { second <- c.Shutdown(cancelled) }()
	select {
	case err := <-second:
		if err != context.Canceled {
			t.Fatalf("second Shutdown: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the second Shutdown tore the client down instead of waiting")
	}
	close(release)
	if err := <-first; err != nil {
		t.Fatalf("first Shutdown lost events: %v", err)
	}
	if err := c.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
}
