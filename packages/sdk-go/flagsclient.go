package ket

import (
	"bufio"
	"compress/gzip"
	"container/list"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"maps"
	mrand "math/rand/v2"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"ket.dev/go/flags"
	"ket.dev/go/wire"
)

// EvalContext is what flag rules read (05 §3.5, §19).
type EvalContext struct {
	User   *User               `json:"user,omitempty"`
	Group  map[string]GroupRef `json:"group,omitempty"`
	Device map[string]any      `json:"device,omitempty"`
	App    *App                `json:"app,omitempty"`
	Client string              `json:"client,omitempty"`
	Env    string              `json:"env,omitempty"`
	Ctx    map[string]any      `json:"ctx,omitempty"`
}

// User is the evaluated user: the app user id, the anonymous id, and person properties.
type User struct {
	AppID       string         `json:"appId,omitempty"`
	AnonymousID string         `json:"anonymousId,omitempty"`
	Props       map[string]any `json:"props,omitempty"`
}

// GroupRef is one group the user belongs to.
type GroupRef struct {
	ID    string         `json:"id"`
	Props map[string]any `json:"props,omitempty"`
}

// App is the calling app's version and build.
type App struct {
	Version string `json:"version,omitempty"`
	Build   string `json:"build,omitempty"`
}

// Details is one flag evaluation (05 §19).
type Details = flags.Result

// ErrNotReady is the errorCode of a read before the first rules payload (05 §6.3); ErrInvalidContext of a read
// whose EvalContext cannot be encoded as JSON (a NaN or infinite number, a func or chan).
const (
	ErrNotReady       = "NOT_READY"
	ErrRemoteTimeout  = "REMOTE_TIMEOUT"
	ErrInvalidContext = "INVALID_CONTEXT"
)

const (
	exposedMax    = 50_000
	exposedTTL    = time.Hour
	remoteMax     = 10_000
	streamIdle    = 60 * time.Second
	streamBackMin = 500 * time.Millisecond
	streamBackMax = 30 * time.Second
	pollEvery     = 30 * time.Second
	streamFails   = 3
)

type remoteEntry struct {
	at    time.Time
	flags map[string]any
}

// remoteCall is one POST /f/v1/evaluate that concurrent reads of the same context share.
type remoteCall struct {
	done  chan struct{}
	flags map[string]any
	err   error
}

// Flags evaluates feature flags locally from the environment's rules (05 §6.3): GET /f/v1/rules, then the
// GET /f/v1/stream patches, with polling after 3 stream failures. Server-locality flags are asked of Ket
// (POST /f/v1/evaluate) and cached per context. Reads log $flag_exposure events, deduplicated per
// (unit, flag, variant) for 1 h. All methods are safe for concurrent use.
type Flags struct {
	c       *Client
	offline bool

	mu  sync.RWMutex
	rs  *flags.Ruleset
	raw map[string]any

	etag      string // run goroutine only
	ready     chan struct{}
	readyOnce sync.Once

	cmu      sync.Mutex
	cache    map[string]remoteEntry
	inflight map[string]*remoteCall
	gen      uint64 // bumped by clearCache: a fetch started before it does not store its result

	emu     sync.Mutex
	exposed map[string]*list.Element
	order   *list.List
}

type exposure struct {
	key string
	at  time.Time
}

func newFlags(c *Client) *Flags {
	return &Flags{c: c, ready: make(chan struct{}), cache: map[string]remoteEntry{}, inflight: map[string]*remoteCall{}, exposed: map[string]*list.Element{}, order: list.New()}
}

// Ready waits for the first rules payload, up to InitTimeout or until ctx ends.
func (f *Flags) Ready(ctx context.Context) error {
	select {
	case <-f.ready:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-f.c.clock.After(f.c.o.InitTimeout):
		return errors.New("ket: flag rules not loaded")
	}
}

// Bool reads a boolean flag; a missing flag, an error or another type gives def.
func (f *Flags) Bool(ctx context.Context, ec EvalContext, key string, def bool) bool {
	v, ok := f.Evaluate(ctx, ec, key, def, flags.TypeBoolean).Value.(bool)
	if !ok {
		return def
	}
	return v
}

// String reads a string flag.
func (f *Flags) String(ctx context.Context, ec EvalContext, key string, def string) string {
	v, ok := f.Evaluate(ctx, ec, key, def, flags.TypeString).Value.(string)
	if !ok {
		return def
	}
	return v
}

// Number reads a number flag.
func (f *Flags) Number(ctx context.Context, ec EvalContext, key string, def float64) float64 {
	v, ok := f.Evaluate(ctx, ec, key, def, flags.TypeNumber).Value.(float64)
	if !ok {
		return def
	}
	return v
}

// Int reads an integer flag; a non-integer value gives def (TYPE_MISMATCH).
func (f *Flags) Int(ctx context.Context, ec EvalContext, key string, def int64) int64 {
	v, ok := f.Evaluate(ctx, ec, key, def, flags.TypeInteger).Value.(int64)
	if !ok {
		return def
	}
	return v
}

// Enum reads an enum flag; a value or a def outside the flag's members gives def (TYPE_MISMATCH).
func (f *Flags) Enum(ctx context.Context, ec EvalContext, key string, def string) string {
	v, ok := f.Evaluate(ctx, ec, key, def, flags.TypeEnum).Value.(string)
	if !ok {
		return def
	}
	return v
}

// JSON reads a flag of any type, as JSON-shaped Go values.
func (f *Flags) JSON(ctx context.Context, ec EvalContext, key string, def any) any {
	return f.Evaluate(ctx, ec, key, def, flags.TypeJSON).Value
}

// Evaluate returns the full details of one read with the typed accessor typ ("" untyped, or flags.TypeBoolean…),
// logging an exposure. A server-locality flag blocks on Ket for up to RemoteTimeout unless its result is cached.
func (f *Flags) Evaluate(ctx context.Context, ec EvalContext, key string, def any, typ string) Details {
	f.mu.RLock()
	rs := f.rs
	f.mu.RUnlock()
	o := flags.Options{Default: def, Type: typ, Now: f.c.clock.Now().UnixMilli()}
	if rs == nil {
		return Details{Key: key, Value: def, Reason: flags.ReasonError, ErrorCode: ErrNotReady}
	}
	raw, err := json.Marshal(ec)
	if err != nil { // a NaN/Inf, func or chan property: evaluating it as an empty context would be silently wrong
		f.c.logf("flag %s: context cannot be encoded: %v", key, err)
		return Details{Key: key, Value: def, Reason: flags.ReasonError, ErrorCode: ErrInvalidContext}
	}
	m, _ := flags.Decode(raw)
	ctxMap, _ := m.(map[string]any)
	r := rs.Evaluate(key, ctxMap, o)
	src := "local"
	if r.ErrorCode == flags.ErrNeedsRemote && !f.offline {
		r = f.remote(ctx, rs, raw, key, r, o)
		src = "remote"
	}
	f.expose(ctx, ec, r, src)
	return r
}

func (f *Flags) remote(ctx context.Context, rs *flags.Ruleset, ec []byte, key string, stub Details, o flags.Options) Details {
	sum := sha256.Sum256(ec)
	h := hex.EncodeToString(sum[:])
	now := f.c.clock.Now()
	f.cmu.Lock()
	e, ok := f.cache[h]
	if ok && now.Sub(e.at) < f.c.o.ServerFlagTTL {
		f.cmu.Unlock()
	} else {
		var err error
		cl := f.inflight[h]
		if cl == nil { // lead the fetch; concurrent reads of this context wait for it
			cl = &remoteCall{done: make(chan struct{})}
			f.inflight[h] = cl
			gen := f.gen
			f.cmu.Unlock()
			cl.flags, cl.err = f.fetchRemote(ctx, ec, rs.ServerKeys())
			f.cmu.Lock()
			if f.inflight[h] == cl {
				delete(f.inflight, h)
			}
			close(cl.done)
			if cl.err == nil && gen == f.gen {
				if len(f.cache) >= remoteMax {
					for k, x := range f.cache {
						if now.Sub(x.at) >= f.c.o.ServerFlagTTL {
							delete(f.cache, k)
						}
					}
					if len(f.cache) >= remoteMax {
						clear(f.cache) // shortcut: drops all at the cap; an LRU if a server sees >10k live contexts per 30 s
					}
				}
				f.cache[h] = remoteEntry{at: now, flags: cl.flags}
			}
			f.cmu.Unlock()
			err = cl.err
		} else {
			f.cmu.Unlock()
			select {
			case <-cl.done:
				err = cl.err
			case <-ctx.Done():
				err = ctx.Err()
			}
		}
		if err != nil {
			if errors.Is(err, context.DeadlineExceeded) {
				stub.ErrorCode = ErrRemoteTimeout
			}
			return stub
		}
		e = remoteEntry{at: now, flags: cl.flags}
	}
	x, _ := e.flags[key].(map[string]any)
	if x == nil {
		return Details{Key: key, Value: o.Default, Reason: flags.ReasonError, ErrorCode: flags.ErrFlagNotFound}
	}
	str := func(k string) string { s, _ := x[k].(string); return s }
	fv, _ := x["fv"].(float64)
	r := Details{
		Key: key, Value: x["value"], Variant: str("variant"), Reason: str("reason"), ReasonDetail: str("reasonDetail"),
		RuleID: str("ruleId"), FlagVersion: int64(fv), ErrorCode: str("errorCode"), FlagID: str("id"),
		ExperimentID: str("experimentId"), Track: true,
	}
	if r.Reason == flags.ReasonError || r.Reason == "" {
		r.Value, r.Reason = o.Default, flags.ReasonError
	}
	var enum []string
	if l, ok := x["enum"].([]any); ok {
		for _, s := range l {
			if s, ok := s.(string); ok {
				enum = append(enum, s)
			}
		}
	}
	return flags.Typed(r, enum, o)
}

func (f *Flags) fetchRemote(ctx context.Context, ec []byte, keys []string) (map[string]any, error) {
	ctx, cancel := context.WithTimeout(ctx, f.c.o.RemoteTimeout)
	defer cancel()
	kb, _ := json.Marshal(keys)
	body := `{"context":` + string(ec) + `,"keys":` + string(kb) + `,"exposures":"none"}`
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, f.c.host+"/f/v1/evaluate", strings.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+f.c.key)
	req.Header.Set("Content-Type", "application/json")
	injectTrace(ctx, req.Header)
	res, err := f.c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	b, err := io.ReadAll(io.LimitReader(res.Body, 16<<20))
	if err != nil {
		return nil, err
	}
	if res.StatusCode != 200 {
		return nil, errors.New("ket: flag evaluation answered " + strconv.Itoa(res.StatusCode))
	}
	v, err := flags.Decode(b)
	if err != nil {
		return nil, err
	}
	m, _ := v.(map[string]any)
	out, _ := m["flags"].(map[string]any)
	if out == nil {
		out = map[string]any{}
	}
	return out, nil
}

// expose logs a $flag_exposure once per (unit, flag, variant) per hour (05 §6.3, §7.1).
func (f *Flags) expose(ctx context.Context, ec EvalContext, r Details, src string) {
	if r.Reason == flags.ReasonError || strings.HasPrefix(r.Reason, "UNVERIFIED") || r.Reason == "OVERRIDE" || !r.Track {
		return
	}
	var uid, anon string
	if ec.User != nil {
		uid, anon = ec.User.AppID, ec.User.AnonymousID
	}
	if rq := requestFrom(ctx); rq != nil {
		rq.read(r.Key, r.Variant)
	}
	if uid == "" && anon == "" {
		return
	}
	unit := r.Unit
	if unit == "" {
		unit = uid
		if unit == "" {
			unit = anon
		}
	}
	variant := r.Variant
	if variant == "" {
		b, _ := json.Marshal(r.Value)
		variant = string(b)
	}
	if !f.firstExposure(unit+"|"+r.Key+"|"+variant, f.c.clock.Now()) {
		return
	}
	p := Props{{Key: "$flag", Value: r.Key}}
	add := func(k, v string) {
		if v != "" {
			p = append(p, wire.Prop{Key: k, Value: v})
		}
	}
	add("$flag_id", r.FlagID)
	add("$variant", r.Variant)
	add("$reason", r.Reason)
	add("$reason_detail", r.ReasonDetail)
	add("$rule_id", r.RuleID)
	if r.FlagVersion != 0 {
		p = append(p, wire.Prop{Key: "$flag_version", Value: r.FlagVersion})
	}
	add("$experiment_id", r.ExperimentID)
	p = append(p, wire.Prop{Key: "$unit", Value: unit}, wire.Prop{Key: "$eval_source", Value: src})
	f.c.enqueue(Event{Event: "$flag_exposure", TS: f.c.clock.Now().UnixMilli(), AppUserID: uid, AnonymousID: anon, Properties: p})
}

// firstExposure is an LRU of 50k keys with a 1 h TTL.
func (f *Flags) firstExposure(k string, now time.Time) bool {
	f.emu.Lock()
	defer f.emu.Unlock()
	if el, ok := f.exposed[k]; ok {
		x := el.Value.(*exposure)
		if now.Sub(x.at) < exposedTTL {
			return false
		}
		x.at = now
		f.order.MoveToFront(el)
		return true
	}
	f.exposed[k] = f.order.PushFront(&exposure{k, now})
	if f.order.Len() > exposedMax {
		old := f.order.Remove(f.order.Back()).(*exposure)
		delete(f.exposed, old.key)
	}
	return true
}

func (f *Flags) clearCache() {
	f.cmu.Lock()
	clear(f.cache)
	clear(f.inflight)
	f.gen++
	f.cmu.Unlock()
}

func (f *Flags) setPayload(raw map[string]any) error {
	rs, err := flags.LoadRuleset(raw)
	if err != nil {
		return err
	}
	f.mu.Lock()
	f.rs, f.raw = rs, raw
	f.mu.Unlock()
	f.clearCache()
	f.readyOnce.Do(func() { close(f.ready) })
	return nil
}

func (f *Flags) decodePayload(b []byte) error {
	v, err := flags.Decode(b)
	if err != nil {
		return err
	}
	m, ok := v.(map[string]any)
	if !ok {
		return errors.New("ket: rules payload is not an object")
	}
	return f.setPayload(m)
}

func (f *Flags) loadFile(path string) error {
	f.offline = true
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return f.decodePayload(b)
}

func (f *Flags) version() (int64, bool) {
	f.mu.RLock()
	defer f.mu.RUnlock()
	if f.rs == nil {
		return 0, false
	}
	return f.rs.Version, true
}

// patch applies a stream patch ({version, base, upsert, delete, sets, setsDelete}); false: refetch the rules.
func (f *Flags) patch(p map[string]any) bool {
	f.mu.RLock()
	raw, rs := f.raw, f.rs
	f.mu.RUnlock()
	if rs == nil || p["base"] != float64(rs.Version) {
		return false
	}
	next := maps.Clone(raw)
	upsert := map[string]any{}
	var added []string
	ups, _ := p["upsert"].([]any)
	for _, x := range ups {
		if d, ok := x.(map[string]any); ok {
			k, _ := d["key"].(string)
			if _, dup := upsert[k]; !dup {
				added = append(added, k)
			}
			upsert[k] = d
		}
	}
	del := map[string]bool{}
	dels, _ := p["delete"].([]any)
	for _, k := range dels {
		if s, ok := k.(string); ok {
			del[s] = true
		}
	}
	server := false
	old, _ := raw["flags"].([]any)
	out := make([]any, 0, len(old)+len(added))
	for _, x := range old {
		d, _ := x.(map[string]any)
		k, _ := d["key"].(string)
		if rs.IsServer(k) && (del[k] || upsert[k] != nil) {
			server = true
		}
		if u, ok := upsert[k]; ok {
			out = append(out, u)
			added = slices.DeleteFunc(added, func(a string) bool { return a == k })
		} else if !del[k] {
			out = append(out, x)
		}
	}
	for _, k := range added {
		out = append(out, upsert[k])
	}
	for _, x := range upsert {
		if d := x.(map[string]any); d["locality"] == "server" {
			server = true
		}
	}
	sets, _ := raw["sets"].(map[string]any)
	sets = maps.Clone(sets)
	if sets == nil {
		sets = map[string]any{}
	}
	if ps, ok := p["sets"].(map[string]any); ok {
		maps.Copy(sets, ps)
	}
	sd, _ := p["setsDelete"].([]any)
	for _, k := range sd {
		if s, ok := k.(string); ok {
			delete(sets, s)
		}
	}
	next["flags"], next["sets"], next["version"] = out, sets, p["version"]
	nrs, err := flags.LoadRuleset(next)
	if err != nil {
		return false
	}
	f.mu.Lock()
	f.rs, f.raw = nrs, next
	f.mu.Unlock()
	if server {
		f.clearCache()
	}
	return true
}

func (f *Flags) request(ctx context.Context, path string) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, f.c.host+path, nil)
	if err == nil {
		req.Header.Set("Authorization", "Bearer "+f.c.key)
	}
	return req, err
}

func (f *Flags) fetchRules(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, f.c.o.Timeout)
	defer cancel()
	req, err := f.request(ctx, "/f/v1/rules")
	if err != nil {
		return err
	}
	if _, ok := f.version(); ok && f.etag != "" {
		req.Header.Set("If-None-Match", f.etag)
	}
	res, err := f.c.http.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode == http.StatusNotModified {
		return nil
	}
	if res.StatusCode != 200 {
		return errors.New("ket: rules answered " + strconv.Itoa(res.StatusCode))
	}
	var r io.Reader = res.Body
	if !res.Uncompressed && strings.EqualFold(res.Header.Get("Content-Encoding"), "gzip") {
		g, err := gzip.NewReader(res.Body)
		if err != nil {
			return err
		}
		r = g
	}
	b, err := io.ReadAll(io.LimitReader(r, 64<<20))
	if err != nil {
		return err
	}
	if err := f.decodePayload(b); err != nil {
		return err
	}
	f.etag = res.Header.Get("ETag")
	return nil
}

type sse struct{ name, data string }

// readSSE parses text/event-stream and calls emit per dispatched event until emit returns false or the stream ends.
func readSSE(r io.Reader, emit func(sse) bool) {
	br := bufio.NewReader(r)
	var name string
	var data strings.Builder
	has := false
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return
		}
		line = strings.TrimSuffix(strings.TrimSuffix(line, "\n"), "\r")
		if line == "" {
			if has {
				if name == "" {
					name = "message"
				}
				if !emit(sse{name, data.String()}) {
					return
				}
			}
			name, has = "", false
			data.Reset()
			continue
		}
		if line[0] == ':' {
			continue
		}
		field, value, _ := strings.Cut(line, ":")
		value = strings.TrimPrefix(value, " ")
		switch field {
		case "event":
			name = value
		case "data":
			if has {
				data.WriteByte('\n')
			}
			data.WriteString(value)
			has = true
		}
	}
}

// stream follows GET /f/v1/stream until it ends, idles for 60 s or a patch does not apply (refetch).
func (f *Flags) stream(ctx context.Context) (got, refetch bool) {
	sctx, cancel := context.WithCancel(ctx)
	defer cancel()
	path := "/f/v1/stream"
	v, have := f.version()
	if have {
		path += "?since=" + strconv.FormatInt(v, 10)
	}
	req, err := f.request(sctx, path)
	if err != nil {
		return false, false
	}
	req.Header.Set("Accept", "text/event-stream")
	if have {
		req.Header.Set("Last-Event-ID", strconv.FormatInt(v, 10))
	}
	answered := make(chan struct{})
	go func() { // no response headers within streamIdle: cancel, so the stream retries and falls back to polling
		select {
		case <-f.c.clock.After(streamIdle):
			cancel()
		case <-answered:
		}
	}()
	res, err := f.c.http.Do(req)
	close(answered)
	if err != nil {
		return false, false
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return false, false
	}
	events := make(chan sse)
	f.c.wg.Add(1)
	go func() {
		defer f.c.wg.Done()
		defer close(events)
		readSSE(res.Body, func(e sse) bool {
			select {
			case events <- e:
				return true
			case <-sctx.Done():
				return false
			}
		})
	}()
	for {
		select {
		case e, ok := <-events:
			if !ok {
				return got, false
			}
			got = true
			switch e.name {
			case "put":
				if err := f.decodePayload([]byte(e.data)); err != nil {
					f.c.logf("bad rules put: %v", err)
				}
			case "patch":
				m, _ := flags.Decode([]byte(e.data))
				p, _ := m.(map[string]any)
				if p == nil || !f.patch(p) {
					return got, true
				}
			}
		case <-f.c.clock.After(streamIdle):
			return got, false
		case <-ctx.Done():
			return got, false
		}
	}
}

// run keeps the rules current: rules, then the stream; jittered reconnects 0.5 s → 30 s; after 3 stream
// failures the rules are polled with the ETag every 30 s (the stream is retried after each poll).
func (f *Flags) run() {
	defer f.c.wg.Done()
	ctx := f.c.ctx
	fails, refetch := 0, true
	for {
		if refetch || fails >= streamFails {
			if err := f.fetchRules(ctx); err != nil && ctx.Err() == nil {
				f.c.logf("rules fetch failed: %v", err)
			}
		}
		got, again := f.stream(ctx)
		refetch = again
		if ctx.Err() != nil {
			return
		}
		if got {
			fails = 0
		} else {
			fails++
		}
		wait := pollEvery
		if fails < streamFails {
			wait = time.Duration(mrand.Float64() * float64(min(streamBackMax, streamBackMin<<fails)))
		}
		select {
		case <-f.c.clock.After(wait):
		case <-ctx.Done():
			return
		}
	}
}
