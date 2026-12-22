// Package plugin is the backend of the Ket data source for Grafana (docs/plan/12 §7.1): queries go through the Op
// insights.frame, so panels, Grafana alert rules and query caching all run on the Grafana server.
package plugin

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/sync/errgroup"

	"github.com/grafana/grafana-plugin-sdk-go/backend"
	"github.com/grafana/grafana-plugin-sdk-go/backend/httpclient"
	"github.com/grafana/grafana-plugin-sdk-go/backend/instancemgmt"
	"github.com/grafana/grafana-plugin-sdk-go/backend/resource/httpadapter"
	"github.com/grafana/grafana-plugin-sdk-go/data"
)

const (
	queryInsight     = "insight"
	queryKetQL       = "ketql"
	queryAnnotations = "annotations"
)

var (
	_ backend.QueryDataHandler      = (*Datasource)(nil)
	_ backend.CheckHealthHandler    = (*Datasource)(nil)
	_ backend.CallResourceHandler   = (*Datasource)(nil)
	_ instancemgmt.InstanceDisposer = (*Datasource)(nil)
)

// Datasource is one configured Ket data source.
type Datasource struct {
	client *client
	// a settings mistake, reported by every call instead of Grafana's generic "plugin failed to start"
	broken error
	backend.CallResourceHandler
}

// New is the instance factory; Grafana makes a new instance when the settings change.
func New(ctx context.Context, s backend.DataSourceInstanceSettings) (instancemgmt.Instance, error) {
	d := &Datasource{}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /insights", d.insights)
	mux.HandleFunc("GET /schema", d.schema)
	d.CallResourceHandler = httpadapter.New(mux)

	settings, err := loadSettings(s)
	if err != nil {
		d.broken = err
		return d, nil
	}
	opts, err := s.HTTPClientOptions(ctx) // TLS, proxy and custom headers as Grafana configures them
	if err != nil {
		d.broken = err
		return d, nil
	}
	if opts.Timeouts == nil {
		opts.Timeouts = &httpclient.TimeoutOptions{}
	}
	timeouts := *opts.Timeouts
	timeouts.Timeout = settings.timeout()
	opts.Timeouts = &timeouts
	hc, err := httpclient.New(opts)
	if err != nil {
		d.broken = err
		return d, nil
	}
	// followed, a POST becomes a GET and ends in a puzzling 404: `problem` names the address to use instead
	hc.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	d.client = &client{http: hc, s: settings}
	return d, nil
}

// Dispose closes idle connections when the settings change.
func (d *Datasource) Dispose() {
	if d.client != nil {
		d.client.http.CloseIdleConnections()
	}
}

// query is one panel, alert rule or annotation query as the editor saves it (src/types.ts).
type query struct {
	QueryType string         `json:"queryType"`
	InsightID string         `json:"insightId"`
	KetQL     string         `json:"ketql"`
	Params    map[string]any `json:"params"`
	Format    string         `json:"format"`
	Timezone  string         `json:"timezone"`
	// annotations
	Kinds     []string `json:"kinds"`
	Tags      []string `json:"tags"`
	Search    string   `json:"search"`
	AllScopes bool     `json:"allScopes"`
	Limit     int      `json:"limit"`
}

// frameInput is the body of insights.frame.
type frameInput struct {
	InsightID  string         `json:"insight_id,omitempty"`
	KetQL      string         `json:"ketql,omitempty"`
	Params     map[string]any `json:"params,omitempty"`
	From       int64          `json:"from"`
	To         int64          `json:"to"`
	IntervalMS int64          `json:"interval_ms"`
	Timezone   string         `json:"timezone,omitempty"`
	Shape      string         `json:"shape"`
}

// QueryData runs the queries of a panel or an alert rule.
func (d *Datasource) QueryData(ctx context.Context, req *backend.QueryDataRequest) (*backend.QueryDataResponse, error) {
	res := backend.NewQueryDataResponse()
	var mu sync.Mutex
	var g errgroup.Group
	if d.client != nil {
		g.SetLimit(d.client.s.MaxConcurrentQueries)
	}
	for _, q := range req.Queries {
		g.Go(func() error {
			r := d.run(ctx, q)
			mu.Lock()
			defer mu.Unlock()
			res.Responses[q.RefID] = r
			return nil
		})
	}
	return res, g.Wait()
}

func (d *Datasource) run(ctx context.Context, dq backend.DataQuery) backend.DataResponse {
	frame, err := d.frame(ctx, dq)
	if err != nil {
		// Ket's own answers and the user's query, never a fault of the plugin
		return backend.ErrDataResponseWithSource(backend.Status(statusOf(err)), backend.ErrorSourceDownstream, err.Error())
	}
	return backend.DataResponse{Frames: data.Frames{frame}}
}

func (d *Datasource) frame(ctx context.Context, dq backend.DataQuery) (*data.Frame, error) {
	if d.broken != nil {
		return nil, badRequest("%v", d.broken)
	}
	var q query
	if err := json.Unmarshal(dq.JSON, &q); err != nil {
		return nil, badRequest("the query does not parse: %v", err)
	}
	if q.QueryType == "" {
		q.QueryType = dq.QueryType
	}

	in := frameInput{
		From:       dq.TimeRange.From.UnixMilli(),
		To:         dq.TimeRange.To.UnixMilli(),
		IntervalMS: max(dq.Interval.Milliseconds(), 1),
		Params:     q.Params,
		Timezone:   strings.TrimSpace(q.Timezone),
		Shape:      "wide",
	}
	switch q.QueryType {
	case queryAnnotations:
		return d.client.annotations(ctx, dq.RefID, q, dq.TimeRange)
	case queryKetQL:
		if strings.TrimSpace(q.KetQL) == "" {
			return nil, badRequest("write a KetQL query")
		}
		in.KetQL = q.KetQL
	case queryInsight, "":
		if strings.TrimSpace(q.InsightID) == "" {
			return nil, badRequest("choose an insight")
		}
		in.InsightID = strings.TrimSpace(q.InsightID)
	default:
		return nil, badRequest("unknown query type %q: use insight, ketql or annotations", q.QueryType)
	}
	switch q.Format {
	case "", formatTimeSeries:
		q.Format = formatTimeSeries
	case formatTable:
	case formatLong:
		in.Shape = "long"
	default:
		return nil, badRequest("unknown format %q: use time_series, table or long", q.Format)
	}

	var out ketFrame
	if err := d.client.do(ctx, http.MethodPost, "environments/"+d.client.envPath()+"/insights/frame", nil, in, &out); err != nil {
		return nil, err
	}
	frame, err := toFrame(dq.RefID, out, q.Format)
	if err != nil {
		return nil, err
	}
	if q.KetQL != "" && q.QueryType == queryKetQL {
		if frame.Meta == nil {
			frame.SetMeta(&data.FrameMeta{})
		}
		frame.Meta.ExecutedQueryString = q.KetQL
	}
	return frame, nil
}

// CheckHealth is "Save & test": the key and project (insights), then the environment and KetQL.
func (d *Datasource) CheckHealth(ctx context.Context, _ *backend.CheckHealthRequest) (*backend.CheckHealthResult, error) {
	fail := func(err error) (*backend.CheckHealthResult, error) {
		return &backend.CheckHealthResult{Status: backend.HealthStatusError, Message: err.Error()}, nil
	}
	if d.broken != nil {
		return fail(d.broken)
	}
	if _, err := d.client.listInsights(ctx, "", 1); err != nil {
		return fail(err)
	}

	now := time.Now()
	var out ketFrame
	err := d.client.do(ctx, http.MethodPost, "environments/"+d.client.envPath()+"/insights/frame", nil, frameInput{
		KetQL:      "SELECT count() AS n FROM events WHERE timestamp >= {date_from} AND timestamp < {date_to}",
		From:       now.Add(-time.Hour).UnixMilli(),
		To:         now.UnixMilli(),
		IntervalMS: time.Hour.Milliseconds(),
		Shape:      "wide",
	}, &out)
	var ke *ketError
	if errors.As(err, &ke) && ke.status == http.StatusForbidden {
		return &backend.CheckHealthResult{
			Status:  backend.HealthStatusOk,
			Message: "Connected to Ket. Insights work; KetQL queries need sql:read and pii:read on the key.",
		}, nil
	}
	if err != nil {
		return fail(err)
	}
	return &backend.CheckHealthResult{Status: backend.HealthStatusOk, Message: "Connected to Ket."}, nil
}

// insightItem is an insight in the editor's picker, with the parameters a saved SQL insight declares.
type insightItem struct {
	ID     string         `json:"id"`
	Name   string         `json:"name"`
	Kind   string         `json:"kind"`
	Params []insightParam `json:"params"`
}

type insightParam struct {
	Name    string `json:"name"`
	Type    string `json:"type"`
	Default any    `json:"default"`
}

func (c *client) listInsights(ctx context.Context, search string, limit int) ([]insightItem, error) {
	project, err := c.projectPath(ctx)
	if err != nil {
		return nil, err
	}
	params := url.Values{"limit": {strconv.Itoa(limit)}}
	if search != "" {
		params.Set("q", search)
	}
	var page struct {
		Insights []struct {
			ID    string `json:"id"`
			Name  string `json:"name"`
			Query struct {
				Kind   string                  `json:"kind"`
				Params map[string]insightParam `json:"params"`
			} `json:"query"`
		} `json:"insights"`
	}
	if err := c.do(ctx, http.MethodGet, "projects/"+project+"/insights", params, nil, &page); err != nil {
		return nil, err
	}
	out := make([]insightItem, 0, len(page.Insights))
	for _, i := range page.Insights {
		item := insightItem{ID: i.ID, Name: i.Name, Kind: i.Query.Kind, Params: []insightParam{}}
		for name, p := range i.Query.Params {
			p.Name = name
			item.Params = append(item.Params, p)
		}
		slices.SortFunc(item.Params, func(a, b insightParam) int { return strings.Compare(a.Name, b.Name) })
		out = append(out, item)
	}
	return out, nil
}

const pickerPage = 100 // the picker searches on the server, so it needs no further pages

func (d *Datasource) insights(w http.ResponseWriter, r *http.Request) {
	d.resource(w, func() (any, error) {
		return d.client.listInsights(r.Context(), strings.TrimSpace(r.URL.Query().Get("q")), pickerPage)
	})
}

// schema passes sql.schema through: the views, columns and properties the KetQL editor completes.
func (d *Datasource) schema(w http.ResponseWriter, r *http.Request) {
	d.resource(w, func() (any, error) {
		var out json.RawMessage
		err := d.client.do(r.Context(), http.MethodGet, "environments/"+d.client.envPath()+"/schema", nil, nil, &out)
		return out, err
	})
}

func (d *Datasource) resource(w http.ResponseWriter, f func() (any, error)) {
	w.Header().Set("Content-Type", "application/json")
	var out any
	err := d.broken
	if err != nil {
		err = badRequest("%v", err)
	} else {
		out, err = f()
	}
	if err != nil {
		status := statusOf(err)
		if status == http.StatusUnauthorized {
			status = http.StatusBadGateway // a 401 would make Grafana's page think its own session ended
		}
		w.WriteHeader(status)
		out = map[string]string{"message": err.Error()}
	}
	_ = json.NewEncoder(w).Encode(out)
}
