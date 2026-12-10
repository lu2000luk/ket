// Package ket is the Ket server SDK for Go (docs/plan/02-ingestion-and-data-model.md §14.1): a client
// authenticated with an environment's ket_sk_ key that captures events over KPK + zstd from an in-memory queue
// (packages/wire/SDK_SPEC.md §4), mints Ket user tokens and evaluates feature flags locally.
package ket

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	mrand "math/rand/v2"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"ket.dev/go/wire"
)

// Version is the SDK version sent as $lib_version.
const Version = "0.1.0"

const (
	lib         = "ket-go"
	kpkType     = "application/vnd.ket.kpk"
	maxBatch    = 1000
	maxData     = 1 << 20 // compressed body cap (SDK_SPEC.md §2)
	maxStrings  = 65_536
	compressMin = 4096 // bodies under 4 KiB go uncompressed (SDK_SPEC.md §3.6)
	backoffBase = time.Second
	backoffCap  = 5 * time.Minute
	maxAge      = 7 * 24 * time.Hour
	pause       = time.Hour
	drainCap    = 30 * time.Second
)

var retryable = map[int]bool{404: true, 405: true, 408: true, 421: true, 429: true}

// Clock is the time source of a client; tests inject a fake one.
type Clock interface {
	Now() time.Time
	After(d time.Duration) <-chan time.Time
}

type realClock struct{}

func (realClock) Now() time.Time                         { return time.Now() }
func (realClock) After(d time.Duration) <-chan time.Time { return time.After(d) }

// Event and Props are the wire types: a logical event (BeforeSend sees it) and an ordered property map.
type (
	Event = wire.Event
	Props = wire.Props
)

// Options configure a client. Host is required: there is no default Ket host (OD-75).
type Options struct {
	Host string
	// FlushAt is the batch size that triggers a send; default 500, at most 1000.
	FlushAt int
	// FlushInterval is the batch interval; default 1 s.
	FlushInterval time.Duration
	// MaxQueue is the number of events held in memory; past it the oldest are dropped and counted. Default 10,000.
	MaxQueue int
	// Timeout is the per-request timeout of ingest and rules requests; default 10 s.
	Timeout time.Duration
	// IdentitySecret is the environment's identity secret, for MintUserToken.
	IdentitySecret *IdentitySecret
	// BeforeSend runs last on every event, for redaction; nil drops the event.
	BeforeSend func(*Event) *Event
	// Logf receives debug messages; nil is silent. Secrets and bodies are never logged.
	Logf func(format string, args ...any)
	// Transport is the HTTP transport; default http.DefaultTransport.
	Transport http.RoundTripper
	// Clock is the time source; default the system clock.
	Clock Clock

	// Release and Environment label crash reports (e.g. "api@1.4.2", "production").
	Release     string
	Environment string
	// CrashSampleRate is the share of crashes sent, between 0 and 1; 0 (the default) sends all.
	CrashSampleRate float64
	// IgnoreErrors: a crash whose outermost error message, or "type: message", contains one of these is not sent.
	IgnoreErrors []string
	// CrashBeforeSend runs last on every crash with its ket.crash JSON (06 §2.2.2), for redaction; nil drops it.
	CrashBeforeSend func(map[string]any) map[string]any

	// DisableFlags skips the rules download and stream; flag reads then return their defaults.
	DisableFlags bool
	// RulesPath is a rules file (the GET /f/v1/rules payload, `ket flags export`) for offline use: no stream,
	// and server-locality flags return their defaults.
	RulesPath string
	// InitTimeout bounds Flags.Ready; default 2 s.
	InitTimeout time.Duration
	// ServerFlagTTL is how long remote results of server-locality flags are cached per context; default 30 s.
	ServerFlagTTL time.Duration
	// RemoteTimeout is the timeout of POST /f/v1/evaluate for server-locality flags; default 50 ms.
	RemoteTimeout time.Duration
}

type counters struct{ dropped, retries, droppedValues int }

type frame struct {
	id      string
	created time.Time
	events  []Event
	bytes   []byte
	codec   wire.Codec
	stats   Props
}

// Client is a Ket server client. All methods are safe for concurrent use.
type Client struct {
	key, host string
	o         Options
	http      *http.Client
	clock     Clock
	libCtx    Props
	// Flags evaluates feature flags locally (05 §6.3).
	Flags *Flags
	// Annotations writes chart annotations of the key's project (22 §20).
	Annotations *Annotations

	mu          sync.Mutex
	queue       []Event
	frames      []*frame // frozen, oldest first; only the head is in flight
	counters    counters
	nextAt      time.Time
	pausedUntil time.Time
	closed      bool
	crashLost   map[string]int // crashes not sent, by reason, until a client_report carries them

	// owned by the send loop
	sent     map[string]bool
	attempts int
	json     bool
	codec    wire.Codec

	kick     chan struct{}
	crashes  chan crashItem
	flushReq chan chan struct{}
	stop     chan struct{}
	done     chan struct{} // closed when the first Shutdown has finished
	ctx      context.Context
	cancel   context.CancelFunc
	wg       sync.WaitGroup
}

// New starts a client for an environment's ket_sk_ key: the send loop and, unless disabled, the flag rules
// download and stream. Call Shutdown to drain the queue and stop them.
func New(key string, o Options) (*Client, error) {
	if !strings.HasPrefix(key, "ket_sk_") {
		return nil, errors.New("ket: a ket_sk_ server key is required")
	}
	host := strings.TrimRight(o.Host, "/")
	if host == "" {
		return nil, errors.New("ket: Host is required")
	}
	if o.FlushAt <= 0 {
		o.FlushAt = 500
	}
	o.FlushAt = min(o.FlushAt, maxBatch)
	if o.FlushInterval <= 0 {
		o.FlushInterval = time.Second
	}
	if o.MaxQueue <= 0 {
		o.MaxQueue = 10_000
	}
	if o.Timeout <= 0 {
		o.Timeout = 10 * time.Second
	}
	if o.InitTimeout <= 0 {
		o.InitTimeout = 2 * time.Second
	}
	if o.ServerFlagTTL <= 0 {
		o.ServerFlagTTL = 30 * time.Second
	}
	if o.RemoteTimeout <= 0 {
		o.RemoteTimeout = 50 * time.Millisecond
	}
	if o.Clock == nil {
		o.Clock = realClock{}
	}
	c := &Client{
		key: key, host: host, o: o, http: &http.Client{Transport: o.Transport}, clock: o.Clock,
		libCtx: Props{{Key: "$lib", Value: lib}, {Key: "$lib_version", Value: Version}},
		sent:   map[string]bool{}, codec: wire.CodecZstd,
		kick: make(chan struct{}, 1), crashes: make(chan crashItem, crashQueue), crashLost: map[string]int{}, flushReq: make(chan chan struct{}), stop: make(chan struct{}), done: make(chan struct{}),
	}
	c.ctx, c.cancel = context.WithCancel(context.Background())
	c.Flags = newFlags(c)
	c.Annotations = &Annotations{c}
	if o.RulesPath != "" {
		if err := c.Flags.loadFile(o.RulesPath); err != nil {
			c.cancel()
			return nil, err
		}
	} else if !o.DisableFlags {
		c.wg.Add(1)
		go c.Flags.run()
	}
	c.wg.Add(2)
	go c.loop()
	go c.crashLoop()
	return c, nil
}

func (c *Client) logf(format string, args ...any) {
	if c.o.Logf != nil {
		c.o.Logf("[ket] "+format, args...)
	}
}

// Capture is a custom event. DistinctID is the app user id; at least one of DistinctID and AnonymousID is required.
type Capture struct {
	Event       string
	DistinctID  string
	AnonymousID string
	Properties  map[string]any
	Set         map[string]any
	SetOnce     map[string]any
	Unset       []string
	// Timestamp is the event time; default now.
	Timestamp time.Time
	UUID      string
	// SessionID is a browser session id (canonical uuid) to join, e.g. forwarded by the app.
	SessionID string
	Groups    map[string]string
	// Consent is the user's recorded consent, purpose ("analytics", "marketing", "personalization", "replay",
	// "ai_logging") to granted (06 §5.3.3), sent as the event's bitmask. Without it the edge keeps analytics only.
	Consent map[string]bool
}

// SetConsent records a user's consent decision ($consent, the proof row of consent_records.list, 06 §5.3.2), e.g.
// from your own settings page; pass the same purposes as Capture.Consent on later events.
type SetConsent struct {
	DistinctID  string
	AnonymousID string
	Purposes    map[string]bool
	// PolicyVersion is your privacy-policy version; Source is "api" (default), "settings" or "banner".
	PolicyVersion string
	Source        string
	Timestamp     time.Time
	UUID          string
}

// purposes in bit order (06 §5.3.1)
var purposes = []struct {
	name string
	bit  uint16
}{
	{"analytics", wire.ConsentAnalytics},
	{"marketing", wire.ConsentMarketing},
	{"personalization", wire.ConsentPersonalization},
	{"replay", wire.ConsentReplay},
	{"ai_logging", wire.ConsentAILogging},
}

// ConsentBits is the bitmask of a recorded state: PRESENT plus the granted purposes; nil is 0 (no recorded state).
func ConsentBits(p map[string]bool) uint16 {
	if p == nil {
		return 0
	}
	b := wire.ConsentPresent
	for _, x := range purposes {
		if p[x.name] {
			b |= x.bit
		}
	}
	return b
}

// Identify links AnonymousID (if given) to the app user DistinctID, with person properties ($identify).
type Identify struct {
	DistinctID  string
	AnonymousID string
	Set         map[string]any
	SetOnce     map[string]any
	Timestamp   time.Time
	UUID        string
	SessionID   string
}

// Alias makes DistinctID an alias of PreviousID ($create_alias).
type Alias struct {
	DistinctID string
	PreviousID string
	Timestamp  time.Time
	UUID       string
}

// Group sets a group's properties ($groupidentify), attributed to the given ids.
type Group struct {
	DistinctID  string
	AnonymousID string
	GroupType   string
	GroupKey    string
	Properties  map[string]any
	Timestamp   time.Time
	UUID        string
}

func optProps(m map[string]any) Props {
	if m == nil {
		return nil
	}
	return wire.SortedProps(m)
}

func (c *Client) ts(t time.Time) int64 {
	if t.IsZero() {
		t = c.clock.Now()
	}
	return t.UnixMilli()
}

// Capture queues a custom event.
func (c *Client) Capture(e Capture) {
	var groups wire.Groups
	if e.Groups != nil {
		groups = wire.Groups{}
		for _, p := range optProps(toAny(e.Groups)) {
			groups = append(groups, [2]string{p.Key, p.Value.(string)})
		}
	}
	c.enqueue(Event{
		Event: e.Event, TS: c.ts(e.Timestamp), UUID: e.UUID, AnonymousID: e.AnonymousID, AppUserID: e.DistinctID,
		SessionID: e.SessionID, Properties: wire.SortedProps(e.Properties), Set: optProps(e.Set),
		SetOnce: optProps(e.SetOnce), Unset: e.Unset, Groups: groups, Consent: ConsentBits(e.Consent),
	})
}

// SetConsent queues a $consent proof record.
func (c *Client) SetConsent(e SetConsent) {
	states := map[string]any{}
	for _, x := range purposes {
		states[x.name] = "denied"
		if e.Purposes[x.name] {
			states[x.name] = "granted"
		}
	}
	src := e.Source
	if src == "" {
		src = "api"
	}
	props := map[string]any{"purposes": states, "source": src}
	if e.PolicyVersion != "" {
		props["policy_version"] = e.PolicyVersion
	}
	p := e.Purposes
	if p == nil {
		p = map[string]bool{}
	}
	c.enqueue(Event{
		Event: "$consent", TS: c.ts(e.Timestamp), UUID: e.UUID, AnonymousID: e.AnonymousID, AppUserID: e.DistinctID,
		Properties: wire.SortedProps(props), Consent: ConsentBits(p),
	})
}

func toAny(m map[string]string) map[string]any {
	out := make(map[string]any, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}

// Identify queues an $identify event.
func (c *Client) Identify(e Identify) {
	c.enqueue(Event{
		Event: "$identify", TS: c.ts(e.Timestamp), UUID: e.UUID, AnonymousID: e.AnonymousID, AppUserID: e.DistinctID,
		SessionID: e.SessionID, Properties: Props{}, Set: optProps(e.Set), SetOnce: optProps(e.SetOnce),
	})
}

// Alias queues a $create_alias event.
func (c *Client) Alias(e Alias) {
	c.enqueue(Event{
		Event: "$create_alias", TS: c.ts(e.Timestamp), UUID: e.UUID, AppUserID: e.DistinctID,
		Properties: Props{{Key: "$previous_id", Value: e.PreviousID}},
	})
}

// Group queues a $groupidentify event.
func (c *Client) Group(e Group) {
	c.enqueue(Event{
		Event: "$groupidentify", TS: c.ts(e.Timestamp), UUID: e.UUID, AnonymousID: e.AnonymousID, AppUserID: e.DistinctID,
		Properties: Props{{Key: "$group_type", Value: e.GroupType}, {Key: "$group_key", Value: e.GroupKey}},
		Set:        optProps(e.Properties),
	})
}

func (c *Client) enqueue(e Event) {
	c.mu.Lock()
	closed := c.closed
	c.mu.Unlock()
	if closed {
		c.logf("event after shutdown dropped")
		return
	}
	e.Context = c.libCtx
	s := sanitizer{logf: c.logf}
	ok := s.sanitize(&e)
	if ok && c.o.BeforeSend != nil {
		out := c.beforeSend(&e)
		if out == nil {
			c.logf("event dropped by BeforeSend")
			c.addDroppedValues(s.droppedValues)
			return
		}
		e = *out
		ok = s.sanitize(&e)
	}
	c.mu.Lock()
	if c.closed { // Shutdown began after the check above: its drain would not see this event
		c.mu.Unlock()
		c.logf("event after shutdown dropped")
		return
	}
	c.counters.droppedValues += s.droppedValues
	if !ok {
		c.counters.dropped++
		c.mu.Unlock()
		return
	}
	c.queue = append(c.queue, e)
	if len(c.queue) > c.o.MaxQueue {
		c.queue = c.queue[1:]
		c.counters.dropped++
		c.logf("queue full: oldest event dropped")
	}
	c.mu.Unlock()
	select {
	case c.kick <- struct{}{}:
	default:
	}
}

func (c *Client) addDroppedValues(n int) {
	c.mu.Lock()
	c.counters.droppedValues += n
	c.mu.Unlock()
}

func (c *Client) beforeSend(e *Event) (out *Event) {
	cp := *e
	defer func() {
		if r := recover(); r != nil {
			c.logf("BeforeSend panicked; event kept")
			out = e
		}
	}()
	return c.o.BeforeSend(&cp)
}

func (c *Client) loop() {
	defer c.wg.Done()
	var timer <-chan time.Time
	for {
		var reply chan struct{}
		select {
		case <-c.stop:
			return
		case <-c.kick:
			c.mu.Lock()
			n := len(c.queue)
			c.mu.Unlock()
			if n < c.o.FlushAt {
				if timer == nil {
					timer = c.clock.After(c.o.FlushInterval)
				}
				continue
			}
		case reply = <-c.flushReq:
		case <-timer:
		}
		c.pass()
		timer = nil
		c.mu.Lock()
		if c.pendingLocked() {
			timer = c.clock.After(max(c.blockedForLocked(c.clock.Now()), c.o.FlushInterval))
		}
		c.mu.Unlock()
		if reply != nil {
			close(reply)
		}
	}
}

func (c *Client) pendingLocked() bool { return len(c.queue)+len(c.frames) > 0 }

func (c *Client) blockedForLocked(now time.Time) time.Duration {
	t := c.nextAt
	if c.pausedUntil.After(t) {
		t = c.pausedUntil
	}
	return t.Sub(now)
}

// Flush sends what can be sent now. It returns when the queue is empty or waiting out a backoff, or when ctx ends.
func (c *Client) Flush(ctx context.Context) error {
	reply := make(chan struct{})
	select {
	case c.flushReq <- reply:
	case <-c.stop:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
	select {
	case <-reply:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Shutdown stops accepting events and drains the queue, waiting out backoffs for up to 30 s or until ctx ends
// (which also aborts a request in flight), then stops the client's goroutines. It reports undelivered events.
func (c *Client) Shutdown(ctx context.Context) error {
	c.mu.Lock()
	already := c.closed
	c.closed = true
	c.mu.Unlock()
	if already { // wait for the first call's drain instead of aborting it
		select {
		case <-c.done:
			return nil
		default:
		}
		select {
		case <-c.done:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	var err error
	stop := context.AfterFunc(ctx, c.cancel)
	deadline := c.clock.Now().Add(drainCap)
	for ctx.Err() == nil {
		if c.Flush(ctx) != nil {
			break
		}
		c.mu.Lock()
		now := c.clock.Now()
		pending, paused := c.pendingLocked(), now.Before(c.pausedUntil)
		wait := min(c.blockedForLocked(now), deadline.Sub(now))
		c.mu.Unlock()
		if !pending || wait <= 0 || paused {
			break
		}
		select {
		case <-c.clock.After(wait):
		case <-ctx.Done():
		}
	}
	stop()
	c.mu.Lock()
	lost := len(c.queue)
	for _, f := range c.frames {
		lost += len(f.events)
	}
	c.mu.Unlock()
	if lost > 0 {
		c.logf("shutdown: %d events not delivered", lost)
		err = fmt.Errorf("ket: %d events not delivered", lost)
	}
	close(c.stop)
	c.cancel()
	c.wg.Wait()
	close(c.done)
	return err
}

func (c *Client) reset() {
	c.attempts = 0
	c.mu.Lock()
	c.nextAt = time.Time{}
	c.mu.Unlock()
}

func statOf(p Props, k string) int {
	for _, e := range p {
		if e.Key == k {
			n, _ := e.Value.(int)
			return n
		}
	}
	return 0
}

// drop removes the head frame: its events count as dropped and its stats delta goes back to the counters.
func (c *Client) drop(why string) {
	c.mu.Lock()
	f := c.frames[0]
	c.frames = c.frames[1:]
	c.counters.dropped += len(f.events) + statOf(f.stats, "dropped")
	c.counters.retries += statOf(f.stats, "retries")
	c.counters.droppedValues += statOf(f.stats, "dropped_values")
	c.mu.Unlock()
	c.logf("batch %s dropped: %s", f.id, why)
	delete(c.sent, f.id)
	c.reset()
}

func (c *Client) pass() {
	for {
		now := c.clock.Now()
		c.mu.Lock()
		blocked := now.Before(c.pausedUntil) || now.Before(c.nextAt)
		var f *frame
		if len(c.frames) > 0 {
			f = c.frames[0]
		}
		empty := len(c.queue) == 0
		c.mu.Unlock()
		if blocked {
			return
		}
		if f == nil {
			if empty {
				return
			}
			c.freeze(now)
			continue
		}
		if now.Sub(f.created) > maxAge {
			c.drop("older than 7 days")
			continue
		}
		status, retryAfter, text := c.post(f, now)
		switch {
		case status >= 200 && status < 300:
			c.mu.Lock()
			c.frames = c.frames[1:]
			c.mu.Unlock()
			delete(c.sent, f.id)
			c.reset()
		case status == 413:
			if len(f.events) < 2 {
				c.drop("a single event is over the size limit")
				continue
			}
			// new batch ids with the original derived uuids made explicit, so dedup holds (SDK_SPEC.md §4)
			evs := withUUIDs(f.events, f.id)
			mid := (len(evs) + 1) / 2
			a, _, okA := c.build(evs[:mid], newUUIDv7(now), f.stats, f.codec, now)
			b, _, okB := c.build(evs[mid:], newUUIDv7(now), nil, f.codec, now)
			if !okA || !okB {
				c.drop("cannot be split further")
				continue
			}
			a.created, b.created = f.created, f.created.Add(time.Millisecond)
			c.mu.Lock()
			c.frames = append([]*frame{a, b}, c.frames[1:]...)
			c.mu.Unlock()
			delete(c.sent, f.id)
			c.reset()
		case status == 415:
			if f.codec == wire.CodecNone || c.json {
				c.drop("unsupported codec")
				continue
			}
			c.codec = wire.CodecNone
			if f.codec == wire.CodecZstd {
				c.codec = wire.CodecDeflateRaw // zstd → deflate-raw → none
			}
			r, _, ok := c.build(withUUIDs(f.events, f.id), f.id, f.stats, c.codec, now)
			if !ok {
				c.drop("cannot re-encode")
				continue
			}
			r.created = f.created
			c.mu.Lock()
			c.frames[0] = r
			c.mu.Unlock()
		case status == 400 && !c.json && strings.Contains(text, "unsupported_wire_version"):
			c.json = true // for the life of this client; this batch is resent as JSON
		case status == 401 || status == 403:
			c.mu.Lock()
			c.pausedUntil = c.clock.Now().Add(pause)
			c.mu.Unlock()
			c.logf("ingest answered %d: sending paused for 1 h", status)
			return
		case status == 0 || status >= 500 || retryable[status]:
			wait := max(jitter(c.attempts), retryAfter)
			c.attempts++
			c.mu.Lock()
			c.counters.retries++
			c.nextAt = c.clock.Now().Add(wait)
			c.mu.Unlock()
		default:
			c.drop("rejected with " + strconv.Itoa(status))
		}
	}
}

// freeze moves up to 1000 queued events into a frozen frame, fewer when a limit says split.
func (c *Client) freeze(now time.Time) {
	c.mu.Lock()
	n := min(len(c.queue), maxBatch)
	evs0 := c.queue[:n:n] // out of the queue while encoding, so an overflow drop cannot remove them too
	c.queue = c.queue[n:]
	qlen := len(c.queue)
	c.mu.Unlock()
	id := newUUIDv7(now)
	codec := c.codec
	if c.json {
		codec = wire.CodecNone
	}
	for n := len(evs0); ; n = (n + 1) / 2 {
		evs := evs0[:n]
		c.mu.Lock()
		snap := c.counters
		c.mu.Unlock()
		var stats Props
		for _, s := range []struct {
			k string
			v int
		}{{"dropped", snap.dropped}, {"retries", snap.retries}, {"dropped_values", snap.droppedValues}} {
			if s.v != 0 {
				stats = append(stats, wire.Prop{Key: s.k, Value: s.v})
			}
		}
		if stats != nil {
			oldest := evs[0].TS
			for _, e := range evs {
				oldest = min(oldest, e.TS)
			}
			stats = append(stats, wire.Prop{Key: "queue_len", Value: qlen + len(evs0)},
				wire.Prop{Key: "oldest_ms", Value: max(0, now.UnixMilli()-oldest)})
		}
		f, dv, ok := c.build(evs, id, stats, codec, now)
		if !ok && n > 1 {
			continue
		}
		c.mu.Lock()
		c.queue = append(append([]Event(nil), evs0[n:]...), c.queue...)
		if !ok {
			c.counters.dropped++
			c.mu.Unlock()
			c.logf("event dropped: no frame can hold it")
			return
		}
		c.counters.dropped -= snap.dropped
		c.counters.retries -= snap.retries
		c.counters.droppedValues += dv - snap.droppedValues
		c.frames = append(c.frames, f)
		c.mu.Unlock()
		return
	}
}

// build encodes a frame; false when a limit says the batch has to be split.
func (c *Client) build(evs []Event, id string, stats Props, codec wire.Codec, now time.Time) (*frame, int, bool) {
	var rep wire.Report
	body, err := wire.EncodeBody(wire.Batch{Events: evs, SDKStats: stats}, &rep)
	if err != nil {
		c.logf("encode failed: %v", err)
		return nil, 0, false
	}
	if len(body) > wire.MaxBody || rep.Strings > maxStrings {
		return nil, 0, false
	}
	used, data := wire.CodecNone, []byte(nil)
	if codec != wire.CodecNone && len(body) >= compressMin {
		if z, err := wire.Compress(body, codec); err == nil && len(z) < len(body) {
			used, data = codec, z
		}
	}
	if len(data) > maxData || (data == nil && len(body) > maxData) {
		return nil, 0, false
	}
	b, err := wire.EncodeFrame(body, wire.FrameOptions{BatchID: id, SentAt: now.UnixMilli(), EventCount: len(evs), Codec: used, Data: data})
	if err != nil {
		c.logf("frame failed: %v", err)
		return nil, 0, false
	}
	return &frame{id: id, created: now, events: evs, bytes: b, codec: used, stats: stats}, rep.DroppedValues, true
}

// withUUIDs gives every event an explicit uuid: its own, else the one the server derives (SPEC.md §8).
func withUUIDs(evs []Event, batchID string) []Event {
	out := make([]Event, len(evs))
	for i, e := range evs {
		if e.UUID == "" {
			e.UUID, _ = wire.DeriveUUID(e.TS, batchID, i)
		}
		out[i] = e
	}
	return out
}

// jsonBody is the JSON fallback body (02 §5.2); a retry is the same bytes up to sent_at.
func jsonBody(f *frame, now time.Time) ([]byte, error) {
	return wire.Marshal(struct {
		BatchID  string  `json:"batch_id"`
		SentAt   string  `json:"sent_at"`
		Events   []Event `json:"events"`
		SDKStats Props   `json:"sdk_stats,omitempty"`
	}{f.id, now.UTC().Format(wire.TSLayout), withUUIDs(f.events, f.id), f.stats})
}

func (c *Client) post(f *frame, now time.Time) (status int, retryAfter time.Duration, text string) {
	var body []byte
	ctype := kpkType
	if c.json {
		var err error
		if body, err = jsonBody(f, now); err != nil {
			return 400, 0, ""
		}
		ctype = "application/json"
	} else {
		wire.Restamp(f.bytes, now.UnixMilli(), c.sent[f.id])
		body = bytes.Clone(f.bytes) // the transport may still read a body after its response
	}
	c.sent[f.id] = true
	// a black-holed request must not block the queue: the timeout is a network error
	ctx, cancel := context.WithTimeout(c.ctx, c.o.Timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.host+"/i/v1/batch", bytes.NewReader(body))
	if err != nil {
		return 0, 0, ""
	}
	req.Header.Set("Authorization", "Bearer "+c.key)
	req.Header.Set("Content-Type", ctype)
	res, err := c.http.Do(req)
	if err != nil {
		c.logf("send failed: %v", err)
		return 0, 0, ""
	}
	defer res.Body.Close()
	if res.StatusCode == 400 {
		b, _ := io.ReadAll(io.LimitReader(res.Body, 64<<10))
		text = string(b)
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(res.Body, 64<<10))
	return res.StatusCode, c.retryAfter(res.Header), text
}

// retryAfter reads a Retry-After header (seconds or an HTTP date); 0 when absent.
func (c *Client) retryAfter(h http.Header) (d time.Duration) {
	if v := h.Get("Retry-After"); v != "" {
		if s, err := strconv.ParseFloat(v, 64); err == nil {
			d = time.Duration(s * float64(time.Second))
		} else if t, err := http.ParseTime(v); err == nil {
			d = t.Sub(c.clock.Now())
		}
	}
	return max(d, 0)
}

// jitter is the full-jitter backoff of a retry: random up to 1 s * 2^attempts, capped at 5 min.
func jitter(attempts int) time.Duration {
	return time.Duration(mrand.Float64() * min(float64(backoffCap), float64(backoffBase)*math.Pow(2, float64(attempts))))
}

// newUUIDv7 is a batch id: 48-bit epoch ms, version 7, random bits.
func newUUIDv7(now time.Time) string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	var ms [8]byte
	binary.BigEndian.PutUint64(ms[:], uint64(now.UnixMilli()))
	copy(b[:6], ms[2:])
	b[6] = 0x70 | b[6]&0x0f
	b[8] = 0x80 | b[8]&0x3f
	return wire.UUIDString(b)
}
