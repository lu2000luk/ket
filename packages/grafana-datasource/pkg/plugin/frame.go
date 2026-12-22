package plugin

import (
	"encoding/json"
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/grafana/grafana-plugin-sdk-go/data"
)

const (
	formatTimeSeries = "time_series"
	formatTable      = "table"
	formatLong       = "long"
)

// ketFrame is the answer of the Op insights.frame (12 §7.1); times are epoch milliseconds.
type ketFrame struct {
	Fields []struct {
		Name string `json:"name"`
		Type string `json:"type"`
	} `json:"fields"`
	Rows [][]any `json:"rows"`
	Meta struct {
		Rows      int  `json:"rows"`
		Truncated bool `json:"truncated"`
	} `json:"meta"`
}

// toFrame builds the Grafana frame. As a time series, rows are sorted by time and text columns become labels (what
// graphs and alert rules read) and an answer without rows has no fields; a result without a time or a number column
// stays a table.
func toFrame(name string, k ketFrame, format string) (*data.Frame, error) {
	timeCol, hasNumber, hasText := -1, false, false
	for i, f := range k.Fields {
		switch f.Type {
		case "time":
			if timeCol < 0 {
				timeCol = i
			}
		case "number":
			hasNumber = true
		default:
			hasText = true
		}
	}
	for i, row := range k.Rows {
		if len(row) != len(k.Fields) {
			return nil, fmt.Errorf("row %d of Ket's answer has %d values for %d columns", i+1, len(row), len(k.Fields))
		}
	}

	series := format == formatTimeSeries && timeCol >= 0 && hasNumber
	if series {
		for i, row := range k.Rows {
			if _, ok := row[timeCol].(float64); !ok {
				return nil, badRequest("row %d has no time in %q: filter empty times out, or choose the Table format", i+1, k.Fields[timeCol].Name)
			}
		}
		sort.SliceStable(k.Rows, func(a, b int) bool {
			return k.Rows[a][timeCol].(float64) < k.Rows[b][timeCol].(float64)
		})
	}

	frame := data.NewFrame(name)
	// as Grafana's SQL sources do: a long frame without rows is an error to an alert rule, one without fields is No Data
	if series && len(k.Rows) == 0 {
		return frame, nil
	}
	for col, f := range k.Fields {
		field, err := column(f.Name, f.Type, col, k.Rows)
		if err != nil {
			return nil, err
		}
		frame.Fields = append(frame.Fields, field)
	}

	if series {
		if hasText {
			wide, err := data.LongToWide(frame, nil)
			if err != nil {
				return nil, badRequest("the rows do not form time series: %v. Choose the Table format", err)
			}
			frame = wide
			nameSeries(frame)
		}
		frame.SetMeta(&data.FrameMeta{Type: data.FrameTypeTimeSeriesWide, TypeVersion: data.FrameTypeVersion{0, 1}})
	}
	if k.Meta.Truncated {
		notice(frame, fmt.Sprintf("Ket returned only the first %d rows: narrow the time range or aggregate more", len(k.Rows)))
	}
	return frame, nil
}

// nameSeries shows a series by its label values when there is one value column ("signup", not `n {event="signup"}`).
func nameSeries(frame *data.Frame) {
	names := map[string]bool{}
	for _, f := range frame.Fields[1:] {
		names[f.Name] = true
	}
	if len(names) != 1 {
		return
	}
	for _, f := range frame.Fields[1:] {
		keys := make([]string, 0, len(f.Labels))
		for k := range f.Labels {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		parts := make([]string, len(keys))
		for i, k := range keys {
			parts[i] = f.Labels[k]
		}
		if label := strings.Join(parts, " · "); label != "" {
			f.SetConfig(&data.FieldConfig{DisplayNameFromDS: label})
		}
	}
}

func notice(frame *data.Frame, text string) {
	if frame.Meta == nil {
		frame.SetMeta(&data.FrameMeta{})
	}
	frame.Meta.Notices = append(frame.Meta.Notices, data.Notice{Severity: data.NoticeSeverityWarning, Text: text})
}

func column(name, typ string, col int, rows [][]any) (*data.Field, error) {
	bad := func(i int) error {
		return fmt.Errorf("row %d of Ket's answer has a %s column %q with an unreadable value", i+1, typ, name)
	}
	switch typ {
	case "time":
		out := make([]*time.Time, len(rows))
		for i, row := range rows {
			switch v := row[col].(type) {
			case nil:
			case float64:
				t := time.UnixMilli(int64(v)).UTC()
				out[i] = &t
			default:
				return nil, bad(i)
			}
		}
		return data.NewField(name, nil, out), nil
	case "number":
		out := make([]*float64, len(rows))
		for i, row := range rows {
			var n float64
			switch v := row[col].(type) {
			case nil:
				continue
			case float64:
				n = v
			case bool:
				if v {
					n = 1
				}
			case string: // decimals and 64-bit integers may come as text
				p, err := strconv.ParseFloat(v, 64)
				if err != nil {
					return nil, bad(i)
				}
				if math.IsNaN(p) || math.IsInf(p, 0) {
					continue
				}
				n = p
			default:
				return nil, bad(i)
			}
			out[i] = &n
		}
		return data.NewField(name, nil, out), nil
	default:
		out := make([]*string, len(rows))
		for i, row := range rows {
			switch v := row[col].(type) {
			case nil:
			case string:
				out[i] = &v
			default:
				b, err := json.Marshal(v)
				if err != nil {
					return nil, bad(i)
				}
				s := string(b)
				out[i] = &s
			}
		}
		return data.NewField(name, nil, out), nil
	}
}
