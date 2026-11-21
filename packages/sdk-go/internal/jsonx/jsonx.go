// Package jsonx decodes JSON the two ways the SDK needs: ordered objects with i64 integers (KPK input, where
// key order is wire-visible), and plain maps with float64 numbers (flag payloads and contexts, KIR's one number type).
package jsonx

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"math"
	"strconv"
	"strings"

	"ket.dev/go/wire"
)

// BadNumber stands for a number literal outside the double range; the KIR loader rejects trees that hold one.
type BadNumber struct{}

// Ordered decodes objects as wire.Props (key order kept), integer literals as int64 and other numbers as float64.
func Ordered(data []byte) (any, error) { return decode(data, true) }

// Plain decodes objects as map[string]any (a repeated key keeps the last value, as JSON.parse) and numbers as
// float64; a literal past the double range becomes BadNumber.
func Plain(data []byte) (any, error) { return decode(data, false) }

func decode(data []byte, ordered bool) (any, error) {
	d := json.NewDecoder(bytes.NewReader(data))
	d.UseNumber()
	v, err := next(d, ordered)
	if err != nil {
		return nil, err
	}
	if _, err := d.Token(); err != io.EOF {
		return nil, errors.New("jsonx: trailing data")
	}
	return v, nil
}

func next(d *json.Decoder, ordered bool) (any, error) {
	t, err := d.Token()
	if err != nil {
		return nil, err
	}
	switch v := t.(type) {
	case json.Delim:
		if v == '[' {
			out := []any{}
			for d.More() {
				x, err := next(d, ordered)
				if err != nil {
					return nil, err
				}
				out = append(out, x)
			}
			_, err := d.Token()
			return out, err
		}
		var props wire.Props
		m := map[string]any{}
		for d.More() {
			kt, err := d.Token()
			if err != nil {
				return nil, err
			}
			k, _ := kt.(string)
			x, err := next(d, ordered)
			if err != nil {
				return nil, err
			}
			if ordered {
				props = append(props, wire.Prop{Key: k, Value: x})
			} else {
				m[k] = x
			}
		}
		if _, err := d.Token(); err != nil {
			return nil, err
		}
		if ordered {
			if props == nil {
				props = wire.Props{}
			}
			return props, nil
		}
		return m, nil
	case json.Number:
		s := string(v)
		if ordered && !strings.ContainsAny(s, ".eE") {
			return strconv.ParseInt(s, 10, 64)
		}
		f, err := strconv.ParseFloat(s, 64)
		if err != nil || math.IsInf(f, 0) {
			if ordered {
				return nil, errors.New("jsonx: number out of range")
			}
			return BadNumber{}, nil
		}
		return f, nil
	default:
		return v, nil
	}
}
