package plugin

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/grafana/grafana-plugin-sdk-go/backend"
	"github.com/grafana/grafana-plugin-sdk-go/data"
)

const (
	defaultAnnotations = 500
	maxAnnotations     = 10_000
	annotationsPage    = 200 // the page cap of Ket's list Ops
)

type annotation struct {
	StartsAt time.Time  `json:"starts_at"`
	EndsAt   *time.Time `json:"ends_at"`
	Kind     string     `json:"kind"`
	Text     string     `json:"text"`
	Tags     []string   `json:"tags"`
	URL      *string    `json:"url"`
}

// annotations reads Ket's chart annotations over the range as the frame Grafana's annotation layer expects
// (time, timeEnd, title, text, tags).
func (c *client) annotations(ctx context.Context, name string, q query, r backend.TimeRange) (*data.Frame, error) {
	limit := q.Limit
	if limit == 0 {
		limit = defaultAnnotations
	}
	if limit < 1 || limit > maxAnnotations {
		return nil, badRequest("the annotation limit must be between 1 and %d", maxAnnotations)
	}

	project, err := c.projectPath(ctx)
	if err != nil {
		return nil, err
	}
	env, err := c.environmentID(ctx)
	if err != nil {
		return nil, err
	}

	params := url.Values{
		"env_id": {env},
		"from":   {r.From.UTC().Format(time.RFC3339Nano)},
		"to":     {r.To.UTC().Format(time.RFC3339Nano)},
	}
	if !q.AllScopes {
		params.Set("scope", "project")
	}
	for key, list := range map[string][]string{"kinds": q.Kinds, "tags": q.Tags} {
		if len(list) > 0 {
			b, err := json.Marshal(list)
			if err != nil {
				return nil, err
			}
			params.Set(key, string(b))
		}
	}
	if s := strings.TrimSpace(q.Search); s != "" {
		params.Set("q", s)
	}

	var items []annotation
	more := false
	for {
		params.Set("limit", strconv.Itoa(min(annotationsPage, limit-len(items))))
		var page struct {
			Annotations []annotation `json:"annotations"`
			Next        *string      `json:"next"`
		}
		if err := c.do(ctx, http.MethodGet, "projects/"+project+"/annotations", params, nil, &page); err != nil {
			return nil, err
		}
		items = append(items, page.Annotations...)
		more = page.Next != nil && *page.Next != ""
		if !more || len(items) >= limit || len(page.Annotations) == 0 {
			break
		}
		params.Set("after", *page.Next)
	}

	n := len(items)
	starts, ends := make([]time.Time, n), make([]*time.Time, n)
	titles, texts, tags := make([]string, n), make([]string, n), make([]string, n)
	for i, a := range items {
		starts[i], ends[i], titles[i] = a.StartsAt, a.EndsAt, title(a.Kind)
		texts[i] = html.EscapeString(a.Text) // Grafana renders the text as HTML
		if a.URL != nil && (strings.HasPrefix(*a.URL, "https://") || strings.HasPrefix(*a.URL, "http://")) {
			texts[i] += fmt.Sprintf(` <a href="%s" target="_blank" rel="noreferrer">Open</a>`, html.EscapeString(*a.URL))
		}
		tags[i] = strings.Join(append([]string{a.Kind}, a.Tags...), ",")
	}

	frame := data.NewFrame(name,
		data.NewField("time", nil, starts),
		data.NewField("timeEnd", nil, ends),
		data.NewField("title", nil, titles),
		data.NewField("text", nil, texts),
		data.NewField("tags", nil, tags),
	)
	if more {
		notice(frame, fmt.Sprintf("Only the newest %d annotations are shown: raise the limit, or filter by kind or tag", len(items)))
	}
	return frame, nil
}

// title: "ai_routing" → "Ai routing"
func title(kind string) string {
	if kind == "" {
		return ""
	}
	return strings.ToUpper(kind[:1]) + strings.ReplaceAll(kind[1:], "_", " ")
}
