package ket

import (
	"encoding/json"
	"math"
	"reflect"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"ket.dev/go/internal/jsonx"
	"ket.dev/go/wire"
)

// SDK_SPEC.md §2 / 02 §2.2: bad events never reach the network.
const (
	maxName   = 200
	maxStr    = 64 << 10
	maxProps  = 512
	maxEvent  = 256 << 10
	maxDepth  = 8
	maxSafeTS = 1<<53 - 1
)

type sanitizer struct {
	logf          func(string, ...any)
	droppedValues int
}

func truncate(s string) string {
	s = strings.ToValidUTF8(s, "�")
	if len(s) <= maxStr {
		return s
	}
	n := maxStr
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

// plain deep-copies a value into the encoder's basic forms (nil, bool, int64, float64, string, []any, Props)
// under JSON.stringify semantics, with the string and depth limits applied; false leaves it out.
func (s *sanitizer) plain(v any, depth int) (any, bool) {
	switch x := v.(type) {
	case nil:
		return nil, true
	case string:
		return truncate(x), true
	case bool:
		return x, true
	case int:
		return int64(x), true
	case int8:
		return int64(x), true
	case int16:
		return int64(x), true
	case int32:
		return int64(x), true
	case int64:
		return x, true
	case uint:
		return s.plain(uint64(x), depth)
	case uint8:
		return int64(x), true
	case uint16:
		return int64(x), true
	case uint32:
		return int64(x), true
	case uint64:
		if x > math.MaxInt64 {
			return strconv.FormatUint(x, 10), true
		}
		return int64(x), true
	case float32:
		return s.plain(float64(x), depth)
	case float64:
		if math.IsNaN(x) || math.IsInf(x, 0) {
			return nil, true
		}
		return x, true
	case json.Number:
		if i, err := x.Int64(); err == nil {
			return i, true
		}
		if f, err := x.Float64(); err == nil {
			return s.plain(f, depth)
		}
	case time.Time:
		return x.UTC().Format(wire.TSLayout), true
	case []any, Props, map[string]any:
		if depth >= maxDepth {
			b, err := wire.Marshal(x)
			if err != nil {
				break
			}
			return truncate(string(b)), true
		}
		switch y := x.(type) {
		case []any:
			out := make([]any, len(y))
			for i, e := range y {
				out[i], _ = s.plain(e, depth+1) // an item that cannot be encoded becomes null
			}
			return out, true
		case map[string]any:
			return s.props(wire.SortedProps(y), depth+1, false), true
		default:
			return s.props(x.(Props), depth+1, false), true
		}
	default:
		switch reflect.ValueOf(v).Kind() {
		case reflect.Func, reflect.Chan, reflect.UnsafePointer:
			return nil, false // undefined under JSON.stringify: skipped, not counted
		}
		// structs, typed slices and maps, pointers: through their JSON form, field order kept
		if b, err := json.Marshal(v); err == nil {
			if d, err := jsonx.Ordered(b); err == nil {
				return s.plain(d, depth)
			}
		}
	}
	s.droppedValues++
	s.logf("dropped an unserializable value")
	return nil, false
}

func (s *sanitizer) props(p Props, depth int, top bool) Props {
	out := Props{}
	for _, e := range p {
		if len(e.Key) > maxName {
			s.logf("property key over 200 bytes dropped")
			continue
		}
		if top && len(out) >= maxProps {
			s.logf("more than 512 properties: extra keys dropped")
			break
		}
		if v, ok := s.plain(e.Value, depth); ok {
			out = append(out, wire.Prop{Key: e.Key, Value: v})
		}
	}
	return out
}

func validUUID(u string) bool {
	if u == "" {
		return true
	}
	_, err := wire.UUIDBytes(u)
	return err == nil
}

// sanitize applies the client-side limits in place, copying every map; false: drop the event.
func (s *sanitizer) sanitize(e *Event) bool {
	if e.Event == "" || len(e.Event) > maxName {
		s.logf("event dropped: bad name")
		return false
	}
	if len(e.AnonymousID) > maxName || len(e.AppUserID) > maxName || (e.AnonymousID == "" && e.AppUserID == "") {
		s.logf("event dropped: missing or oversized distinct id")
		return false
	}
	if e.TS < 0 || e.TS > maxSafeTS || !validUUID(e.UUID) || !validUUID(e.SessionID) {
		s.logf("event dropped: bad ts or uuid")
		return false
	}
	for _, f := range []*Props{&e.Context, &e.Properties, &e.Set, &e.SetOnce} {
		if *f != nil {
			*f = s.props(*f, 0, f != &e.Context)
		}
	}
	if e.Unset != nil {
		keep := []string{}
		for _, k := range e.Unset {
			if len(k) <= maxName {
				keep = append(keep, k)
			}
		}
		e.Unset = keep
	}
	if e.Groups != nil {
		e.Groups = append(wire.Groups{}, e.Groups...)
	}
	if b, err := json.Marshal(e); err == nil && len(b) > maxEvent {
		s.logf("event dropped: over 256 KiB")
		return false
	}
	return true
}
