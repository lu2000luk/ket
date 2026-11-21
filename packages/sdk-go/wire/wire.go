// Package wire is the KPK v1 encoder (packages/wire/SPEC.md) with the canonical body encoding of
// packages/wire/SDK_SPEC.md §3: EncodeBody's output is byte-identical to the golden vectors.
package wire

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"math"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/klauspost/compress/zstd"
)

// Codec is the frame's compression (SPEC.md §3).
type Codec byte

const (
	CodecNone       Codec = 0
	CodecDeflateRaw Codec = 1
	CodecGzip       Codec = 2
	CodecZstd       Codec = 3
)

// Per-event consent bits (SPEC.md §7).
const (
	ConsentAnalytics       uint16 = 0x0001
	ConsentMarketing       uint16 = 0x0002
	ConsentPersonalization uint16 = 0x0004
	ConsentReplay          uint16 = 0x0008
	ConsentAILogging       uint16 = 0x0010
	ConsentPresent         uint16 = 0x4000
	ConsentCookieless      uint16 = 0x8000
)

// Prop is one entry of an ordered map.
type Prop struct {
	Key   string
	Value any
}

// Props is a map that keeps insertion order, which is visible on the wire (SDK_SPEC.md §3.2). Values are nil,
// bool, Go integers, float32/64, json.Number, string, time.Time, []any, Props or map[string]any (written in
// sorted key order). Anything else cannot be encoded: it is left out and counted in Report.DroppedValues.
type Props []Prop

// MarshalJSON writes the entries in order.
func (p Props) MarshalJSON() ([]byte, error) {
	var b bytes.Buffer
	b.WriteByte('{')
	for i, e := range p {
		if i > 0 {
			b.WriteByte(',')
		}
		k, err := Marshal(e.Key)
		if err != nil {
			return nil, err
		}
		v, err := Marshal(e.Value)
		if err != nil {
			return nil, err
		}
		b.Write(k)
		b.WriteByte(':')
		b.Write(v)
	}
	b.WriteByte('}')
	return b.Bytes(), nil
}

// Groups is an event's group memberships, (type, key) pairs in order.
type Groups [][2]string

// MarshalJSON writes the groups as an object.
func (g Groups) MarshalJSON() ([]byte, error) {
	p := make(Props, len(g))
	for i, x := range g {
		p[i] = Prop{x[0], x[1]}
	}
	return p.MarshalJSON()
}

// Marshal is json.Marshal without HTML escaping, as JSON.stringify.
func Marshal(v any) ([]byte, error) {
	var b bytes.Buffer
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(false)
	if err := e.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(b.Bytes(), []byte("\n")), nil
}

// Event is a logical event in the field names of the JSON batch shape (02 §5.2). An empty string is an absent
// id; a nil Set, SetOnce, Unset or Groups is absent, a non-nil empty one is present.
type Event struct {
	Event       string   `json:"event"`
	TS          int64    `json:"ts"`
	UUID        string   `json:"uuid,omitempty"`
	AnonymousID string   `json:"anonymous_id,omitempty"`
	AppUserID   string   `json:"app_user_id,omitempty"`
	SessionID   string   `json:"session_id,omitempty"`
	Context     Props    `json:"context,omitempty"`
	Consent     uint16   `json:"consent,omitempty"`
	Properties  Props    `json:"properties,omitempty"`
	Set         Props    `json:"set,omitempty"`
	SetOnce     Props    `json:"set_once,omitempty"`
	Unset       []string `json:"unset,omitempty"`
	Groups      Groups   `json:"groups,omitempty"`
}

// Identity is one IDENTITY entry: a Ket user token for an app user of the batch.
type Identity struct {
	AppUserID string `json:"app_user_id"`
	Token     string `json:"token"`
}

// Batch is what one body holds. A nil SDKStats writes no SDK_STATS section.
type Batch struct {
	Events   []Event
	Identity []Identity
	SDKStats Props
}

// Report is what EncodeBody left out, and the STRINGS count (65,536 at most per batch).
type Report struct {
	DroppedValues int
	Strings       int
}

const (
	tNull   = 0x00
	tFalse  = 0x01
	tTrue   = 0x02
	tInt    = 0x03
	tFloat  = 0x04
	tStr    = 0x05
	tInline = 0x06
	tArray  = 0x07
	tObject = 0x08
	tTS     = 0x09
	tUUID   = 0x0a
	tBool   = 0x10

	maxFields  = 64
	maxSchemas = 64
	maxDepth   = 8
	inlineOver = 256
	maxSafe    = 1<<53 - 1
	// TSLayout is the timestamp string form (UTC, 3 fraction digits) the encoder maps to the timestamp tag.
	TSLayout = "2006-01-02T15:04:05.000Z"
)

var (
	uuidRE = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	tsRE   = regexp.MustCompile(`^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$`)
)

// wf makes a string well-formed UTF-8 (SDK_SPEC.md §3.2: what cannot be decoded becomes U+FFFD).
func wf(s string) string { return strings.ToValidUTF8(s, "�") }

type norm struct {
	tag byte
	v   any
}

type kv struct {
	k string
	n norm
}

type table struct {
	idx  map[string]int
	list []string
}

func (t *table) intern(s string) int {
	if i, ok := t.idx[s]; ok {
		return i
	}
	if t.idx == nil {
		t.idx = map[string]int{}
	}
	t.idx[s] = len(t.list)
	t.list = append(t.list, s)
	return len(t.list) - 1
}

type enc struct {
	base    int64
	dropped int
	strs    table
	uuids   table
}

func uv(o []byte, n uint64) []byte { return binary.AppendUvarint(o, n) }

// zigzag in 64-bit integer arithmetic (SDK_SPEC.md §3.3.1)
func sv(o []byte, n int64) []byte { return uv(o, uint64(n<<1)^uint64(n>>63)) }

func intNorm(n int64) norm { return norm{tInt, n} }

// norm maps a value under JSON.stringify semantics (SDK_SPEC.md §3.2); false: leave it out.
func (e *enc) norm(v any, depth int) (norm, bool) {
	switch x := v.(type) {
	case nil:
		return norm{tNull, nil}, true
	case bool:
		if x {
			return norm{tTrue, true}, true
		}
		return norm{tFalse, false}, true
	case int:
		return intNorm(int64(x)), true
	case int8:
		return intNorm(int64(x)), true
	case int16:
		return intNorm(int64(x)), true
	case int32:
		return intNorm(int64(x)), true
	case int64:
		return intNorm(x), true
	case uint8:
		return intNorm(int64(x)), true
	case uint16:
		return intNorm(int64(x)), true
	case uint32:
		return intNorm(int64(x)), true
	case uint:
		return e.norm(uint64(x), depth)
	case uint64:
		if x > math.MaxInt64 {
			e.dropped++
			return norm{}, false
		}
		return intNorm(int64(x)), true
	case float32:
		return floatNorm(float64(x)), true
	case float64:
		return floatNorm(x), true
	case json.Number:
		if i, err := strconv.ParseInt(string(x), 10, 64); err == nil {
			return intNorm(i), true
		}
		f, err := strconv.ParseFloat(string(x), 64)
		if err != nil {
			e.dropped++
			return norm{}, false
		}
		return floatNorm(f), true
	case string:
		return strNorm(x), true
	case time.Time:
		return norm{tTS, x.UnixMilli()}, true
	case []any, Props, map[string]any:
		if depth >= maxDepth {
			b, err := Marshal(x)
			if err != nil {
				e.dropped++
				return norm{}, false
			}
			return strNorm(string(b)), true
		}
		if a, ok := x.([]any); ok {
			return norm{tArray, a}, true
		}
		return norm{tObject, x}, true
	}
	e.dropped++
	return norm{}, false
}

func floatNorm(f float64) norm {
	if math.IsNaN(f) || math.IsInf(f, 0) {
		return norm{tNull, nil}
	}
	if f == math.Trunc(f) && math.Abs(f) <= maxSafe {
		return intNorm(int64(f)) // -0 too: JSON.stringify(-0) is 0
	}
	return norm{tFloat, f}
}

func strNorm(s string) norm {
	w := wf(s)
	if len(w) == 36 && uuidRE.MatchString(w) {
		return norm{tUUID, w}
	}
	if len(w) == 24 && tsRE.MatchString(w) {
		if t, err := time.Parse(TSLayout, w); err == nil && t.UTC().Format(TSLayout) == w {
			return norm{tTS, t.UnixMilli()}
		}
	}
	if len(w) > inlineOver {
		return norm{tInline, w}
	}
	return norm{tStr, w}
}

// SortedProps turns a map into Props in sorted key order.
func SortedProps(m map[string]any) Props {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	p := make(Props, len(keys))
	for i, k := range keys {
		p[i] = Prop{k, m[k]}
	}
	return p
}

func (e *enc) entries(obj any, depth int) []kv {
	var ps Props
	switch o := obj.(type) {
	case Props:
		ps = o
	case map[string]any:
		ps = SortedProps(o)
	}
	var out []kv
	seen := map[string]bool{}
	for _, p := range ps {
		k := wf(p.Key)
		if seen[k] {
			continue // two keys equal after U+FFFD replacement: the first wins
		}
		if n, ok := e.norm(p.Value, depth); ok {
			seen[k] = true
			out = append(out, kv{k, n})
		}
	}
	return out
}

func (e *enc) str(o []byte, s string) []byte { return uv(o, uint64(e.strs.intern(wf(s)))) }

func (e *enc) payload(o []byte, n norm, depth int) []byte {
	switch n.tag {
	case tInt:
		return sv(o, n.v.(int64))
	case tFloat:
		return binary.LittleEndian.AppendUint64(o, math.Float64bits(n.v.(float64)))
	case tStr:
		return e.str(o, n.v.(string))
	case tInline:
		s := n.v.(string)
		return append(uv(o, uint64(len(s))), s...)
	case tArray:
		items := n.v.([]any)
		o = uv(o, uint64(len(items)))
		for _, x := range items {
			m, ok := e.norm(x, depth+1)
			if !ok {
				m = norm{tNull, nil}
			}
			o = append(o, m.tag)
			o = e.payload(o, m, depth+1)
		}
		return o
	case tObject:
		return e.writeMap(o, e.entries(n.v, depth+1), depth+1)
	case tTS:
		return sv(o, n.v.(int64)-e.base)
	case tUUID:
		return uv(o, uint64(e.uuids.intern(n.v.(string))))
	case tBool:
		if n.v.(bool) {
			return append(o, 1)
		}
		return append(o, 0)
	}
	return o
}

func (e *enc) writeMap(o []byte, es []kv, depth int) []byte {
	o = uv(o, uint64(len(es)))
	for _, x := range es {
		o = e.str(o, x.k)
		o = append(o, x.n.tag)
		o = e.payload(o, x.n, depth)
	}
	return o
}

func (e *enc) optStr(o []byte, s string) []byte {
	if s == "" {
		return append(o, 0)
	}
	return uv(o, uint64(e.strs.intern(wf(s))+1))
}

func fieldType(n norm) byte {
	if n.tag == tTrue || n.tag == tFalse {
		return tBool
	}
	return n.tag
}

func section(o []byte, typ byte, p []byte) []byte {
	o = append(o, typ)
	return append(uv(o, uint64(len(p))), p...)
}

func list(o []byte, typ byte, items [][]byte) []byte {
	p := uv(nil, uint64(len(items)))
	for _, x := range items {
		p = append(p, x...)
	}
	return section(o, typ, p)
}

func schemaKey(name string, fs []kv) string {
	var k strings.Builder
	k.WriteString(strconv.Quote(name))
	for _, f := range fs {
		k.WriteString(strconv.Quote(f.k))
		k.WriteByte(fieldType(f.n))
	}
	return k.String()
}

// EncodeBody returns the uncompressed KPK body (SPEC.md §4) in the canonical encoding (SDK_SPEC.md §3). It
// fails only for a malformed event (a negative ts, a bad uuid); a value it cannot encode is left out and
// counted in r.DroppedValues.
func EncodeBody(b Batch, r *Report) ([]byte, error) {
	e := &enc{}
	if len(b.Events) > 0 {
		e.base = math.MaxInt64
	}
	for _, ev := range b.Events {
		if ev.TS < 0 {
			return nil, errors.New("kpk: bad ts")
		}
		e.base = min(e.base, ev.TS)
	}
	var ctxs, schemas table
	var ctxBytes, schemaBytes [][]byte
	var ev []byte
	for _, x := range b.Events {
		name := wf(x.Event)
		var ps []kv
		if x.Properties != nil {
			ps = e.entries(x.Properties, 0)
		}
		var fields, extra []kv
		for _, p := range ps {
			if p.n.tag != tNull && len(fields) < maxFields {
				fields = append(fields, p)
			} else {
				extra = append(extra, p)
			}
		}
		sk := schemaKey(name, fields)
		if _, ok := schemas.idx[sk]; !ok && len(schemas.list) >= maxSchemas {
			fields, extra = nil, ps
			sk = schemaKey(name, nil)
		}
		if _, ok := schemas.idx[sk]; !ok {
			s := e.str(nil, name)
			s = uv(s, uint64(len(fields)))
			for _, f := range fields {
				s = e.str(s, f.k)
				s = append(s, fieldType(f.n))
			}
			schemaBytes = append(schemaBytes, s)
		}
		schema := schemas.intern(sk)

		var head byte
		if x.UUID != "" {
			head |= 1
		}
		if len(extra) > 0 {
			head |= 2
		}
		if x.Set != nil {
			head |= 4
		}
		if x.SetOnce != nil {
			head |= 8
		}
		if x.Unset != nil {
			head |= 16
		}
		if x.Groups != nil {
			head |= 32
		}
		ev = append(ev, head)
		ev = uv(ev, uint64(schema))
		ev = uv(ev, uint64(x.TS-e.base))
		ev = e.optStr(ev, x.AnonymousID)
		ev = e.optStr(ev, x.AppUserID)
		if x.SessionID == "" {
			ev = append(ev, 0)
		} else {
			ev = uv(ev, uint64(e.uuids.intern(strings.ToLower(x.SessionID))+1))
		}
		if x.Context == nil {
			ev = append(ev, 0)
		} else {
			c := e.writeMap(nil, e.entries(x.Context, 0), 0)
			if _, ok := ctxs.idx[string(c)]; !ok {
				ctxBytes = append(ctxBytes, c)
			}
			ev = uv(ev, uint64(ctxs.intern(string(c))+1))
		}
		ev = binary.LittleEndian.AppendUint16(ev, x.Consent)
		if x.UUID != "" {
			ev = uv(ev, uint64(e.uuids.intern(strings.ToLower(x.UUID))))
		}
		for i := 0; i < len(fields); i += 8 {
			ev = append(ev, byte(1<<min(len(fields)-i, 8)-1))
		}
		for _, f := range fields {
			ev = e.payload(ev, norm{fieldType(f.n), f.n.v}, 0)
		}
		if len(extra) > 0 {
			ev = e.writeMap(ev, extra, 0)
		}
		if x.Set != nil {
			ev = e.writeMap(ev, e.entries(x.Set, 0), 0)
		}
		if x.SetOnce != nil {
			ev = e.writeMap(ev, e.entries(x.SetOnce, 0), 0)
		}
		if x.Unset != nil {
			ev = uv(ev, uint64(len(x.Unset)))
			for _, k := range x.Unset {
				ev = e.str(ev, k)
			}
		}
		if x.Groups != nil {
			ev = uv(ev, uint64(len(x.Groups)))
			for _, g := range x.Groups {
				ev = e.str(ev, g[0])
				ev = e.str(ev, g[1])
			}
		}
	}

	var stats []byte
	if b.SDKStats != nil {
		stats = e.writeMap(nil, e.entries(b.SDKStats, 0), 0)
	}
	var ids []byte
	if len(b.Identity) > 0 {
		ids = uv(nil, uint64(len(b.Identity)))
		for _, id := range b.Identity {
			ids = e.str(ids, id.AppUserID)
			ids = uv(ids, uint64(len(id.Token)))
			ids = append(ids, id.Token...)
		}
	}

	body := binary.LittleEndian.AppendUint64(nil, uint64(e.base))
	s := uv(nil, uint64(len(e.strs.list)))
	for _, x := range e.strs.list {
		s = append(uv(s, uint64(len(x))), x...)
	}
	body = section(body, 0x01, s)
	if len(e.uuids.list) > 0 {
		u := uv(nil, uint64(len(e.uuids.list)))
		for _, x := range e.uuids.list {
			b, err := UUIDBytes(x)
			if err != nil {
				return nil, err
			}
			u = append(u, b[:]...)
		}
		body = section(body, 0x02, u)
	}
	if len(ctxBytes) > 0 {
		body = list(body, 0x03, ctxBytes)
	}
	body = list(body, 0x04, schemaBytes)
	body = section(body, 0x05, append(uv(nil, uint64(len(b.Events))), ev...))
	if b.SDKStats != nil {
		body = section(body, 0x80, stats)
	}
	if len(ids) > 0 {
		body = section(body, 0x81, ids)
	}
	if r != nil {
		r.DroppedValues = e.dropped
		r.Strings = len(e.strs.list)
	}
	return body, nil
}

// UUIDBytes parses a canonical uuid (any case) into its 16 bytes.
func UUIDBytes(s string) ([16]byte, error) {
	var b [16]byte
	h := strings.ToLower(s)
	if !uuidRE.MatchString(h) {
		return b, fmt.Errorf("kpk: not a uuid: %q", s)
	}
	_, err := hex.Decode(b[:], []byte(strings.ReplaceAll(h, "-", "")))
	return b, err
}

// UUIDString formats 16 bytes as a lowercase canonical uuid.
func UUIDString(b [16]byte) string {
	h := hex.EncodeToString(b[:])
	return h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}

// DeriveUUID is the uuid the server derives for event i of a batch without an explicit one (SPEC.md §8).
func DeriveUUID(ts int64, batchID string, i int) (string, error) {
	b, err := UUIDBytes(batchID)
	if err != nil {
		return "", err
	}
	var u [16]byte
	for k := 0; k < 6; k++ {
		u[k] = byte(uint64(ts) >> (8 * (5 - k)))
	}
	u[6] = 0x70 | b[6]&0x0f
	u[7] = b[7]
	u[8] = 0x80 | b[8]&0x3f
	for k := 9; k < 16; k++ {
		u[k] = b[k] ^ byte(uint64(i)>>(8*(15-k)))
	}
	return UUIDString(u), nil
}

// FrameOptions are the header fields of a frame (SPEC.md §3).
type FrameOptions struct {
	// BatchID is a UUIDv7, generated once per batch and kept on every retry.
	BatchID string
	// SentAt is the client wall clock at this send attempt (epoch ms).
	SentAt int64
	// EventCount is the number of events the body holds, 1..1000.
	EventCount int
	Codec      Codec
	// Data is the body compressed with Codec; required unless Codec is CodecNone (which sends the body).
	Data  []byte
	CRC   bool
	Retry bool
}

// MaxBody is the largest uncompressed body (4 MiB).
const MaxBody = 4 << 20

// EncodeFrame returns the frame: the header (never compressed) and the data.
func EncodeFrame(body []byte, o FrameOptions) ([]byte, error) {
	if o.EventCount < 1 || o.EventCount > 1000 {
		return nil, errors.New("kpk: 1..1000 events")
	}
	if len(body) > MaxBody {
		return nil, errors.New("kpk: body over 4 MiB")
	}
	if o.Codec > CodecZstd {
		return nil, errors.New("kpk: bad codec")
	}
	if o.Codec != CodecNone && o.Data == nil {
		return nil, errors.New("kpk: codec without compressed data")
	}
	id, err := UUIDBytes(o.BatchID)
	if err != nil {
		return nil, err
	}
	data := body
	if o.Codec != CodecNone {
		data = o.Data
	}
	var flags byte
	if o.CRC {
		flags |= 2
	}
	if o.Retry {
		flags |= 4
	}
	f := []byte{'K', 'P', 'K', 1, byte(o.Codec), flags}
	f = binary.LittleEndian.AppendUint16(f, uint16(o.EventCount))
	f = append(f, id[:]...)
	f = binary.LittleEndian.AppendUint64(f, uint64(o.SentAt))
	f = binary.LittleEndian.AppendUint32(f, uint32(len(body)))
	if o.CRC {
		f = binary.LittleEndian.AppendUint32(f, CRC32C(body))
	}
	return append(f, data...), nil
}

// Restamp prepares a persisted frame for a send, in place: a new sent_at_ms, and the RETRY flag when retry.
func Restamp(frame []byte, sentAt int64, retry bool) {
	if retry {
		frame[5] |= 4
	}
	binary.LittleEndian.PutUint64(frame[24:32], uint64(sentAt))
}

var castagnoli = crc32.MakeTable(crc32.Castagnoli)

// CRC32C is the checksum of the CRC frame flag (Castagnoli).
func CRC32C(b []byte) uint32 { return crc32.Checksum(b, castagnoli) }

var (
	zstdOnce sync.Once
	zstdEnc  *zstd.Encoder
	zstdErr  error
)

// Compress compresses a body with a codec into one deflate-raw stream, gzip member or zstd frame.
func Compress(body []byte, c Codec) ([]byte, error) {
	var b bytes.Buffer
	switch c {
	case CodecDeflateRaw, CodecGzip:
		var w interface {
			Write([]byte) (int, error)
			Close() error
		}
		if c == CodecGzip {
			w = gzip.NewWriter(&b)
		} else {
			w, _ = flate.NewWriter(&b, flate.DefaultCompression)
		}
		if _, err := w.Write(body); err != nil {
			return nil, err
		}
		if err := w.Close(); err != nil {
			return nil, err
		}
		return b.Bytes(), nil
	case CodecZstd:
		zstdOnce.Do(func() { zstdEnc, zstdErr = zstd.NewWriter(nil, zstd.WithEncoderConcurrency(1)) })
		if zstdErr != nil {
			return nil, zstdErr
		}
		return zstdEnc.EncodeAll(body, nil), nil
	}
	return nil, fmt.Errorf("kpk: no compressor for codec %d", c)
}
