package ket

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	mrand "math/rand/v2"
	"net/http"
	"path"
	"runtime"
	"runtime/debug"
	"slices"
	"strings"
	"time"

	"ket.dev/go/wire"
)

// Crash reporting (06 §2): crashes go as one ket.crash item per envelope to POST /i/v1/envelope.
const (
	envelopeType  = "application/x-ket-envelope"
	maxExceptions = 10
	maxFrames     = 250
	crashQueue    = 30 // envelopes held for sending; past it new crashes are dropped (06 §2.1)
	crashTimeout  = 5 * time.Second
)

type crashFrame struct {
	Function string `json:"function,omitempty"`
	Module   string `json:"module,omitempty"`
	AbsPath  string `json:"abs_path,omitempty"`
	Filename string `json:"filename,omitempty"`
	Lineno   int    `json:"lineno,omitempty"`
	InApp    bool   `json:"in_app"`
}

type crashException struct {
	Type      string         `json:"type"`
	Value     string         `json:"value"`
	Mechanism map[string]any `json:"mechanism"`
	Stack     *crashStack    `json:"stacktrace,omitempty"`
}

type crashStack struct {
	Frames []crashFrame `json:"frames"`
}

type crashRequest struct {
	Method  string            `json:"method"`
	URL     string            `json:"url"`
	Headers map[string]string `json:"headers,omitempty"`
}

type crashEvent struct {
	EventID     string            `json:"event_id"`
	Timestamp   int64             `json:"timestamp"`
	Platform    string            `json:"platform"`
	Level       string            `json:"level"`
	Handled     bool              `json:"handled"`
	Release     string            `json:"release,omitempty"`
	Environment string            `json:"environment,omitempty"`
	Exception   []crashException  `json:"exception"`
	Contexts    map[string]any    `json:"contexts"`
	Tags        map[string]string `json:"tags,omitempty"`
	Extra       map[string]any    `json:"extra,omitempty"`
	Request     *crashRequest     `json:"request,omitempty"`
	User        map[string]string `json:"user,omitempty"`
	SessionID   string            `json:"session_id,omitempty"`
	SDK         map[string]string `json:"sdk"`
}

// CrashOptions tune one crash report.
type CrashOptions struct {
	// Level is debug, info, warning, error (default) or fatal.
	Level string
	Tags  map[string]string
	Extra map[string]any
}

var sdkDir = func() string {
	_, file, _, _ := runtime.Caller(0)
	return path.Dir(file)
}()

// sdkFrame: a frame of this package (its tests excepted), left out of reported stacks.
func sdkFrame(file string) bool {
	return path.Dir(file) == sdkDir && !strings.HasSuffix(file, "_test.go")
}

// stack is the calling goroutine's stack, oldest call first, without runtime and SDK frames on top.
func stack(skip int) *crashStack {
	pcs := make([]uintptr, 128)
	n := runtime.Callers(skip, pcs)
	fs := runtime.CallersFrames(pcs[:n])
	var out []crashFrame
	for {
		f, more := fs.Next()
		fn := f.Function
		if !strings.HasPrefix(fn, "runtime.") && !sdkFrame(f.File) {
			pkg := fn
			if i := strings.LastIndex(pkg, "/"); i >= 0 {
				if j := strings.Index(pkg[i:], "."); j >= 0 {
					pkg = pkg[:i+j]
				}
			} else if j := strings.Index(pkg, "."); j >= 0 {
				pkg = pkg[:j]
			}
			out = append(out, crashFrame{
				Function: fn, Module: pkg, AbsPath: f.File, Filename: f.File[strings.LastIndex(f.File, "/")+1:],
				Lineno: f.Line, InApp: inApp(pkg, f.File),
			})
		}
		if !more {
			break
		}
	}
	slices.Reverse(out)
	if len(out) > maxFrames {
		out = append(out[:50:50], out[len(out)-200:]...)
	}
	return &crashStack{Frames: out}
}

// mainModule is the main module's path, so frames of a dot-less module ("module api") count as in-app.
var mainModule = func() string {
	if bi, ok := debug.ReadBuildInfo(); ok {
		return bi.Main.Path
	}
	return ""
}()

// inApp: package main or the main module; otherwise a dotted first path element (the standard library has
// none) whose file is not in the module cache or a vendor directory (dependencies).
func inApp(pkg, file string) bool {
	if pkg == "main" || mainModule != "" && (pkg == mainModule || strings.HasPrefix(pkg, mainModule+"/")) {
		return true
	}
	if strings.Contains(file, "/pkg/mod/") || strings.Contains(file, "/vendor/") {
		return false
	}
	first, _, _ := strings.Cut(pkg, "/")
	return strings.Contains(first, ".")
}

func typeName(v any) string { return strings.TrimPrefix(fmt.Sprintf("%T", v), "*") }

// chain lists an error and its causes (errors.Unwrap and errors.Join), innermost first, at most 10.
func chain(err error, mech map[string]any) []crashException {
	var out []crashException
	var walk func(error)
	walk = func(e error) {
		if e == nil || len(out) >= maxExceptions {
			return
		}
		out = append(out, crashException{Type: typeName(e), Value: e.Error(), Mechanism: mech})
		switch u := e.(type) {
		case interface{ Unwrap() []error }:
			for _, x := range u.Unwrap() {
				walk(x)
			}
		case interface{ Unwrap() error }:
			walk(u.Unwrap())
		}
	}
	walk(err)
	slices.Reverse(out)
	return out
}

type crashItem struct {
	id   string
	item []byte // the ket.crash JSON
}

// ignored: IgnoreErrors matches the outermost exception's value or "type: value" (as sdk-js does).
func (c *Client) ignored(ex []crashException) bool {
	x := ex[len(ex)-1]
	for _, p := range c.o.IgnoreErrors {
		if p != "" && (strings.Contains(x.Value, p) || strings.Contains(x.Type+": "+x.Value, p)) {
			return true
		}
	}
	return false
}

// discard counts a crash that is not sent, for the client_report item of the next envelope.
func (c *Client) discard(reason string) {
	c.mu.Lock()
	c.crashLost[reason]++
	c.mu.Unlock()
}

func (c *Client) crash(ctx context.Context, ex []crashException, handled bool, o CrashOptions, skip int) {
	if len(ex) == 0 || c.ignored(ex) {
		return
	}
	if r := c.o.CrashSampleRate; r > 0 && r < 1 && mrand.Float64() >= r {
		c.discard("sample_rate")
		return
	}
	ex[len(ex)-1].Stack = stack(skip + 1)
	now := c.clock.Now()
	level := o.Level
	if level == "" {
		level = "error"
	}
	e := crashEvent{
		EventID: newUUIDv7(now), Timestamp: now.UnixMilli(), Platform: "go", Level: level, Handled: handled,
		Release: c.o.Release, Environment: c.o.Environment, Exception: ex, Tags: o.Tags, Extra: map[string]any{},
		Contexts: map[string]any{
			"runtime": map[string]string{"name": "go", "version": runtime.Version()},
			"os":      map[string]string{"name": runtime.GOOS},
			"device":  map[string]string{"arch": runtime.GOARCH},
		},
		SDK: map[string]string{"name": lib, "version": Version},
	}
	for k, v := range o.Extra {
		e.Extra[k] = v
	}
	if rq := requestFrom(ctx); rq != nil {
		e.User = map[string]string{} // only non-empty ids: the server would attribute "" to one phantom app user
		if rq.DistinctID != "" {
			e.User["app_user_id"] = rq.DistinctID
		}
		if rq.AnonymousID != "" {
			e.User["anonymous_id"] = rq.AnonymousID
		}
		if len(e.User) == 0 {
			e.User = nil
		}
		e.SessionID = rq.SessionID
		if af := rq.activeFlags(); len(af) > 0 {
			e.Extra["$active_flags"] = af
		}
		if rq.Request != nil {
			e.Request = &crashRequest{Method: rq.Request.Method, URL: rq.Request.URL.Path,
				Headers: map[string]string{"User-Agent": rq.Request.UserAgent()}}
		}
	}
	item, err := json.Marshal(e)
	if err != nil { // an Extra value that cannot be marshalled (NaN, a func): leave out only those values
		for k, v := range e.Extra {
			if _, err := json.Marshal(v); err != nil {
				delete(e.Extra, k)
			}
		}
		if item, err = json.Marshal(e); err != nil {
			c.logf("crash dropped: %v", err)
			return
		}
	}
	it := crashItem{id: e.EventID, item: item}
	if c.o.CrashBeforeSend != nil {
		var ok bool
		if it, ok = c.crashBeforeSend(it); !ok {
			c.discard("before_send")
			return
		}
	}
	// the closed check and the enqueue share c.mu with Shutdown's closed = true, so its drain sees every queued envelope
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		c.sendEnvelope(it) // after Shutdown: send now
		return
	}
	select {
	case c.crashes <- it:
	default:
		c.crashLost["queue_overflow"]++
		c.logf("crash dropped: %d envelopes already queued", crashQueue)
	}
	c.mu.Unlock()
}

// crashBeforeSend runs CrashBeforeSend on the ket.crash JSON; false drops the crash. A panic keeps it unchanged.
func (c *Client) crashBeforeSend(it crashItem) (out crashItem, ok bool) {
	var m map[string]any
	if json.Unmarshal(it.item, &m) != nil {
		return it, true
	}
	defer func() {
		if r := recover(); r != nil {
			c.logf("CrashBeforeSend panicked; crash kept")
			out, ok = it, true
		}
	}()
	m = c.o.CrashBeforeSend(m)
	if m == nil {
		return it, false
	}
	b, err := json.Marshal(m)
	if err != nil {
		c.logf("CrashBeforeSend result cannot be marshalled; crash dropped")
		return it, false
	}
	if id, _ := m["event_id"].(string); id != "" {
		it.id = id
	}
	it.item = b
	return it, true
}

// settled: delivered, or rejected for good (any 4xx but the retryable ones and 401/403).
func settled(status int) bool {
	return status >= 200 && status < 300 ||
		status >= 400 && status < 500 && !retryable[status] && status != 401 && status != 403
}

// sendEnvelope posts one crash with a client_report item of the crashes dropped so far; 0 is a network error.
func (c *Client) sendEnvelope(it crashItem) (status int, retryAfter time.Duration) {
	now := c.clock.Now()
	c.mu.Lock()
	report := maps.Clone(c.crashLost)
	c.mu.Unlock()
	header, _ := json.Marshal(map[string]any{
		"sdk": map[string]string{"name": lib, "version": Version}, "sent_at": now.UTC().Format(wire.TSLayout),
		"event_id": it.id,
	})
	parts := [][]byte{header}
	add := func(typ string, item []byte) {
		ih, _ := json.Marshal(map[string]any{"type": typ, "length": len(item), "content_type": "application/json"})
		parts = append(parts, ih, item)
	}
	add("ket.crash", it.item)
	if len(report) > 0 {
		de := make([]map[string]any, 0, len(report))
		for reason, n := range report {
			de = append(de, map[string]any{"reason": reason, "category": "error", "quantity": n})
		}
		b, _ := json.Marshal(map[string]any{"timestamp": now.UTC().Format(wire.TSLayout), "discarded_events": de})
		add("client_report", b)
	}
	env := bytes.Join(append(parts, nil), []byte("\n"))
	ctx, cancel := context.WithTimeout(context.Background(), crashTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.host+"/i/v1/envelope", bytes.NewReader(env))
	if err != nil {
		return 400, 0
	}
	req.Header.Set("Authorization", "Bearer "+c.key)
	req.Header.Set("Content-Type", envelopeType)
	res, err := c.http.Do(req)
	if err != nil {
		c.logf("crash send failed: %v", err)
		return 0, 0
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(res.Body, 64<<10))
	res.Body.Close()
	if res.StatusCode != 200 {
		c.logf("crash envelope answered %d", res.StatusCode)
	}
	if settled(res.StatusCode) {
		c.mu.Lock()
		for reason, n := range report {
			if c.crashLost[reason] -= n; c.crashLost[reason] <= 0 {
				delete(c.crashLost, reason)
			}
		}
		c.mu.Unlock()
	}
	return res.StatusCode, c.retryAfter(res.Header)
}

// crashLoop sends queued crash envelopes one at a time, with the event queue's backoff for 408/429/5xx/network
// errors and a 1 h pause on 401/403. At Shutdown it tries each queued envelope once more (unless paused), then stops.
func (c *Client) crashLoop() {
	defer c.wg.Done()
	var head *crashItem
	paused := false
	defer func() {
		if head != nil && !paused {
			c.sendEnvelope(*head)
		}
		for {
			select {
			case it := <-c.crashes:
				if !paused {
					c.sendEnvelope(it)
				}
			default:
				return
			}
		}
	}()
	attempts := 0
	for {
		select {
		case it := <-c.crashes:
			head = &it
		case <-c.stop:
			return
		}
		for head != nil {
			status, ra := c.sendEnvelope(*head)
			if settled(status) {
				head, attempts = nil, 0
				break
			}
			wait := max(jitter(attempts), ra)
			attempts++
			if paused = status == 401 || status == 403; paused {
				c.logf("crash ingest answered %d: sending paused for 1 h", status)
				wait = pause
			}
			select {
			case <-c.clock.After(wait):
				paused = false
			case <-c.stop:
				return
			}
		}
	}
}

// CaptureException reports a handled error with its Unwrap/Join chain, the stack of the caller, and the user,
// session and active flags of ctx (see Middleware). It does not block on the network.
func (c *Client) CaptureException(ctx context.Context, err error, o CrashOptions) {
	if err == nil {
		return
	}
	c.crash(ctx, chain(err, map[string]any{"type": "generic", "handled": true}), true, o, 3)
}

// panicExceptions turns a recovered value into the exception list of an unhandled crash.
func panicExceptions(v any) []crashException {
	mech := map[string]any{"type": "recover", "handled": false}
	if err, ok := v.(error); ok {
		return chain(err, mech)
	}
	return []crashException{{Type: "panic", Value: fmt.Sprint(v), Mechanism: mech}}
}

// Recover reports a panic as a fatal, unhandled crash and stops it; use it deferred at the top of a goroutine:
//
//	go func() { defer client.Recover(ctx); work() }()
//
// It must be called directly by the deferred call (recover only works there). The process keeps running.
func (c *Client) Recover(ctx context.Context) {
	if v := recover(); v != nil {
		c.crash(ctx, panicExceptions(v), false, CrashOptions{Level: "fatal"}, 3)
	}
}

// errAbort is http.ErrAbortHandler: a deliberate abort, never a crash.
var errAbort = http.ErrAbortHandler

func isAbort(v any) bool { e, ok := v.(error); return ok && errors.Is(e, errAbort) }
