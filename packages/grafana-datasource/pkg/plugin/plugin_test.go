package plugin

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/grafana/grafana-plugin-sdk-go/backend"
	"github.com/grafana/grafana-plugin-sdk-go/data"
)

// The contract: requests and answers are checked against Ket's committed OpenAPI spec, so a changed Op fails here.
type openAPI struct {
	Paths map[string]map[string]struct {
		Parameters  []parameter `json:"parameters"`
		RequestBody struct {
			Content map[string]struct {
				Schema struct {
					Properties map[string]json.RawMessage `json:"properties"`
				} `json:"schema"`
			} `json:"content"`
		} `json:"requestBody"`
	} `json:"paths"`
}

type parameter struct {
	Name string `json:"name"`
}

func spec(t *testing.T) openAPI {
	t.Helper()
	raw, err := os.ReadFile("../../../../server/priv/openapi/ket.json")
	if err != nil {
		t.Fatal(err)
	}
	var s openAPI
	if err := json.Unmarshal(raw, &s); err != nil {
		t.Fatal(err)
	}
	return s
}

type call struct {
	method, path, auth string
	query              map[string]string
	body               map[string]any
}

// fakeKet answers the paths of routes ("POST /api/v1/…") and records the calls.
func fakeKet(t *testing.T, routes map[string]http.HandlerFunc) (*httptest.Server, func() []call) {
	t.Helper()
	calls := make(chan call, 100)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c := call{method: r.Method, path: r.URL.Path, auth: r.Header.Get("Authorization"), query: map[string]string{}}
		for k := range r.URL.Query() {
			c.query[k] = r.URL.Query().Get(k)
		}
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &c.body)
		calls <- c
		h, ok := routes[r.Method+" "+r.URL.Path]
		if !ok {
			t.Errorf("unexpected call %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusTeapot)
			return
		}
		h(w, r)
	}))
	t.Cleanup(srv.Close)
	return srv, func() []call {
		var out []call
		for {
			select {
			case c := <-calls:
				out = append(out, c)
			default:
				return out
			}
		}
	}
}

func reply(status int, body string) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	}
}

func source(t *testing.T, url, jsonData string) *Datasource {
	t.Helper()
	i, err := New(context.Background(), backend.DataSourceInstanceSettings{
		URL:                     url,
		JSONData:                []byte(jsonData),
		DecryptedSecureJSONData: map[string]string{"apiKey": "ket_sk_test"},
	})
	if err != nil {
		t.Fatal(err)
	}
	d := i.(*Datasource)
	t.Cleanup(d.Dispose)
	return d
}

var (
	from = time.Date(2026, 3, 1, 0, 0, 0, 0, time.UTC)
	to   = from.Add(48 * time.Hour)
)

func ask(t *testing.T, d *Datasource, queries ...string) map[string]backend.DataResponse {
	t.Helper()
	req := &backend.QueryDataRequest{}
	for i, q := range queries {
		req.Queries = append(req.Queries, backend.DataQuery{
			RefID: string(rune('A' + i)), JSON: []byte(q), Interval: time.Hour,
			TimeRange: backend.TimeRange{From: from, To: to},
		})
	}
	res, err := d.QueryData(context.Background(), req)
	if err != nil {
		t.Fatal(err)
	}
	return res.Responses
}

const envFrame = "/api/v1/environments/env_1/insights/frame"

func TestInsightQuery(t *testing.T) {
	srv, calls := fakeKet(t, map[string]http.HandlerFunc{
		"POST " + envFrame: reply(200, `{"fields":[{"name":"Date","type":"time"},{"name":"view","type":"number"}],
			"rows":[[1772409600000,132],[1772323200000,null]],"meta":{"rows":2,"truncated":true,"timezone":"UTC"}}`),
	})
	r := ask(t, source(t, srv.URL+"/api/v1/", `{"envId":"env_1"}`),
		`{"queryType":"insight","insightId":"ins_1","params":{"plan":"pro"},"timezone":"Europe/Rome"}`)["A"]
	if r.Error != nil {
		t.Fatal(r.Error)
	}

	f := r.Frames[0]
	if got := f.Fields[0].At(0).(*time.Time); !got.Equal(from) {
		t.Errorf("rows are not sorted by time: %v first", got)
	}
	if f.Fields[1].At(0).(*float64) != nil || *f.Fields[1].At(1).(*float64) != 132 {
		t.Errorf("values: %v", f.Fields[1])
	}
	if f.Meta.Type != data.FrameTypeTimeSeriesWide || len(f.Meta.Notices) != 1 {
		t.Errorf("meta: %+v", f.Meta)
	}

	c := calls()[0]
	if c.auth != "Bearer ket_sk_test" {
		t.Errorf("auth %q", c.auth)
	}
	want := map[string]any{"insight_id": "ins_1", "from": 1772323200000.0, "to": 1772496000000.0, "interval_ms": 3600000.0,
		"params": map[string]any{"plan": "pro"}, "timezone": "Europe/Rome", "shape": "wide"}
	got, _ := json.Marshal(c.body)
	expect, _ := json.Marshal(want)
	if string(got) != string(expect) {
		t.Errorf("body %s, want %s", got, expect)
	}
}

func TestKetQLTimeSeriesAndTable(t *testing.T) {
	srv, _ := fakeKet(t, map[string]http.HandlerFunc{
		"POST " + envFrame: reply(200, `{"fields":[{"name":"time","type":"time"},{"name":"event","type":"string"},{"name":"n","type":"number"}],
			"rows":[[1772326800000,"view",3],[1772323200000,"signup","12.5"],[1772323200000,"view",1]],"meta":{}}`),
	})
	d := source(t, srv.URL, `{"envId":"env_1"}`)
	res := ask(t, d, `{"queryType":"ketql","ketql":"SELECT 1"}`, `{"queryType":"ketql","ketql":"SELECT 1","format":"table"}`)

	series := res["A"].Frames[0]
	if len(series.Fields) != 3 || series.Fields[1].Labels["event"] != "signup" || series.Fields[2].Config.DisplayNameFromDS != "view" {
		t.Fatalf("text columns did not become labels: %v", series.Fields)
	}
	if v := series.Fields[1].At(0).(*float64); *v != 12.5 {
		t.Errorf("a decimal sent as text: %v", *v)
	}
	if series.Meta.ExecutedQueryString != "SELECT 1" {
		t.Errorf("meta: %+v", series.Meta)
	}
	table := res["B"].Frames[0]
	if table.Rows() != 3 || *table.Fields[1].At(0).(*string) != "view" {
		t.Errorf("the table keeps Ket's rows and order: %v", table.Fields)
	}
}

// An alert rule reads a frame without fields as No Data; a long frame without rows fails the rule.
func TestNoRows(t *testing.T) {
	srv, _ := fakeKet(t, map[string]http.HandlerFunc{
		"POST " + envFrame: reply(200, `{"fields":[{"name":"time","type":"time"},{"name":"script","type":"string"},{"name":"n","type":"number"}],"rows":[],"meta":{}}`),
	})
	res := ask(t, source(t, srv.URL, `{"envId":"env_1"}`),
		`{"queryType":"ketql","ketql":"SELECT 1"}`, `{"queryType":"ketql","ketql":"SELECT 1","format":"table"}`)
	if r := res["A"]; r.Error != nil || len(r.Frames) != 1 || len(r.Frames[0].Fields) != 0 {
		t.Errorf("time series: %v %v", r.Error, r.Frames)
	}
	if r := res["B"]; r.Error != nil || len(r.Frames[0].Fields) != 3 {
		t.Errorf("the table keeps its columns: %v %v", r.Error, r.Frames)
	}
}

func TestTimeSeriesNeedsTimes(t *testing.T) {
	srv, _ := fakeKet(t, map[string]http.HandlerFunc{
		"POST " + envFrame: reply(200, `{"fields":[{"name":"time","type":"time"},{"name":"n","type":"number"}],"rows":[[null,1]],"meta":{}}`),
	})
	r := ask(t, source(t, srv.URL, `{"envId":"env_1"}`), `{"queryType":"ketql","ketql":"SELECT 1"}`)["A"]
	if r.Error == nil || !strings.Contains(r.Error.Error(), "Table format") {
		t.Errorf("error %v", r.Error)
	}
}

func TestErrorsSayHowToFixThem(t *testing.T) {
	for name, c := range map[string]struct {
		h      http.HandlerFunc
		status int
		want   []string
	}{
		"problem": {reply(400, `{"title":"no value for parameter plan","status":400,"code":"invalid_input"}`), 400, []string{"no value for parameter plan", "invalid_input"}},
		"key":     {reply(401, `{"title":"invalid key","code":"unauthenticated"}`), 401, []string{"invalid key", "API key"}},
		"scope":   {reply(403, `{"title":"a SQL export needs sql:read","code":"forbidden"}`), 403, []string{"needs sql:read", "IP allowlist"}},
		"rate": {func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Retry-After", "7")
			reply(429, `{"title":"rate limited","code":"rate_limited"}`)(w, r)
		}, 429, []string{"7 s"}},
		"server": {reply(503, `{"title":"analytics unavailable","code":"unavailable","request_id":"req_9"}`), 503, []string{"req_9"}},
		"redirect": {func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "https://ket.example.com"+r.URL.Path, http.StatusMovedPermanently)
		}, 502, []string{"redirects to https://ket.example.com:"}},
		"not ket":  {reply(200, `<html>`), 502, []string{"did not answer with Ket's JSON"}},
		"no route": {reply(404, `nope`), 404, []string{"no Ket API"}},
		"too big":  {reply(200, `"`+strings.Repeat("x", 1<<20)+`"`), 413, []string{"1 MB", "Maximum response"}},
		"timeout": {func(_ http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			<-r.Context().Done()
		}, 504, []string{"within 1 s", "Timeout"}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			srv, _ := fakeKet(t, map[string]http.HandlerFunc{"POST " + envFrame: c.h})
			r := ask(t, source(t, srv.URL, `{"envId":"env_1","maxResponseMB":1,"timeout":1}`), `{"queryType":"insight","insightId":"ins_1"}`)["A"]
			if r.Error == nil || int(r.Status) != c.status || r.ErrorSource != backend.ErrorSourceDownstream {
				t.Fatalf("%v (%d, %s)", r.Error, r.Status, r.ErrorSource)
			}
			for _, w := range c.want {
				if !strings.Contains(r.Error.Error(), w) {
					t.Errorf("%q does not mention %q", r.Error, w)
				}
			}
			if strings.Contains(r.Error.Error(), "ket_sk_test") {
				t.Error("the error shows the API key")
			}
		})
	}
}

func TestUnreachable(t *testing.T) {
	srv, _ := fakeKet(t, nil)
	srv.Close()
	r := ask(t, source(t, srv.URL, `{}`), `{"queryType":"insight","insightId":"ins_1"}`)["A"]
	if r.Error == nil || !strings.Contains(r.Error.Error(), "cannot reach Ket") {
		t.Errorf("error %v", r.Error)
	}
}

func TestAnnotations(t *testing.T) {
	const list = "/api/v1/projects/prj_1/annotations"
	page := 0
	srv, calls := fakeKet(t, map[string]http.HandlerFunc{
		"GET /api/v1/environments/env_1": reply(200, `{"id":"env_1","project_id":"prj_1"}`),
		"GET " + list: func(w http.ResponseWriter, r *http.Request) {
			page++
			if page == 1 {
				reply(200, `{"annotations":[{"starts_at":"2026-03-01T10:00:00.000000Z","ends_at":"2026-03-01T11:00:00Z","kind":"incident",
					"text":"p95 > 2 s <b>","tags":["api"],"url":"https://ket.example.com/x?a=1&b=2"}],"next":"c1"}`)(w, r)
				return
			}
			reply(200, `{"annotations":[{"starts_at":"2026-03-01T09:00:00Z","ends_at":null,"kind":"script_deploy","text":"checkout","tags":[],"url":"javascript:alert(1)"}],"next":"c2"}`)(w, r)
		},
	})
	d := source(t, srv.URL, `{"envId":"env_1"}`)
	r := ask(t, d, `{"queryType":"annotations","kinds":["incident"],"tags":["a,b"],"search":" p95 ","limit":2}`)["A"]
	if r.Error != nil {
		t.Fatal(r.Error)
	}

	f := r.Frames[0]
	cell := func(name string, row int) any {
		field, _ := f.FieldByName(name)
		return field.At(row)
	}
	if cell("title", 1) != "Script deploy" || cell("tags", 0) != "incident,api" || cell("timeEnd", 1).(*time.Time) != nil {
		t.Errorf("frame: %v", f.Fields)
	}
	if got := cell("text", 0); got != `p95 &gt; 2 s &lt;b&gt; <a href="https://ket.example.com/x?a=1&amp;b=2" target="_blank" rel="noreferrer">Open</a>` {
		t.Errorf("text %v", got)
	}
	if got := cell("text", 1); got != "checkout" {
		t.Errorf("a javascript: link was kept: %v", got)
	}
	if len(f.Meta.Notices) != 1 {
		t.Error("no notice that more annotations exist")
	}

	cs := calls()
	if len(cs) != 3 {
		t.Fatalf("%d calls", len(cs))
	}
	q := cs[1].query
	if q["env_id"] != "env_1" || q["scope"] != "project" || q["kinds"] != `["incident"]` || q["tags"] != `["a,b"]` || q["q"] != "p95" || q["limit"] != "2" || q["from"] != "2026-03-01T00:00:00Z" {
		t.Errorf("query %v", q)
	}
	if cs[2].query["after"] != "c1" || cs[2].query["limit"] != "1" {
		t.Errorf("second page %v", cs[2].query)
	}
}

func TestHealth(t *testing.T) {
	ok := reply(200, `{"fields":[{"name":"n","type":"number"}],"rows":[[0]],"meta":{}}`)
	insights := reply(200, `{"insights":[],"next":null,"total":0}`)
	const list = "GET /api/v1/projects/current/insights"
	const frame = "POST /api/v1/environments/current/insights/frame"

	for name, c := range map[string]struct {
		routes map[string]http.HandlerFunc
		status backend.HealthStatus
		want   string
	}{
		"ok":       {map[string]http.HandlerFunc{list: insights, frame: ok}, backend.HealthStatusOk, "Connected to Ket."},
		"no sql":   {map[string]http.HandlerFunc{list: insights, frame: reply(403, `{"title":"x","code":"forbidden"}`)}, backend.HealthStatusOk, "sql:read"},
		"bad key":  {map[string]http.HandlerFunc{list: reply(401, `{"title":"invalid key","code":"unauthenticated"}`)}, backend.HealthStatusError, "invalid key"},
		"no store": {map[string]http.HandlerFunc{list: insights, frame: reply(503, `{"title":"analytics unavailable","code":"unavailable"}`)}, backend.HealthStatusError, "analytics unavailable"},
	} {
		t.Run(name, func(t *testing.T) {
			srv, _ := fakeKet(t, c.routes)
			r, err := source(t, srv.URL, `{}`).CheckHealth(context.Background(), &backend.CheckHealthRequest{})
			if err != nil || r.Status != c.status || !strings.Contains(r.Message, c.want) {
				t.Errorf("%v %v", r, err)
			}
		})
	}
}

func TestSettings(t *testing.T) {
	for want, s := range map[string]backend.DataSourceInstanceSettings{
		"no Ket URL":              {},
		"must look like":          {URL: "ket.example.com"},
		"without credentials":     {URL: "https://a:b@ket.example.com"},
		"no API key":              {URL: "https://ket.example.com"},
		"env_…":                   {URL: "https://k", JSONData: []byte(`{"envId":"../../x"}`), DecryptedSecureJSONData: map[string]string{"apiKey": "k"}},
		"prj_…":                   {URL: "https://k", JSONData: []byte(`{"projectId":"env_1"}`), DecryptedSecureJSONData: map[string]string{"apiKey": "k"}},
		"between 1 and 600":       {URL: "https://k", JSONData: []byte(`{"timeout":601}`), DecryptedSecureJSONData: map[string]string{"apiKey": "k"}},
		"maxResponseMB must be":   {URL: "https://k", JSONData: []byte(`{"maxResponseMB":-1}`), DecryptedSecureJSONData: map[string]string{"apiKey": "k"}},
		"jsonData does not parse": {URL: "https://k", JSONData: []byte(`[]`)},
	} {
		i, err := New(context.Background(), s)
		if err != nil {
			t.Fatal(err)
		}
		d := i.(*Datasource)
		h, _ := d.CheckHealth(context.Background(), &backend.CheckHealthRequest{})
		if h.Status != backend.HealthStatusError || !strings.Contains(h.Message, want) {
			t.Errorf("%q: %q", want, h.Message)
		}
		if r := ask(t, d, `{}`)["A"]; r.Error == nil || r.Error.Error() != h.Message {
			t.Errorf("query error %v", r.Error)
		}
	}
}

type sender struct{ res *backend.CallResourceResponse }

func (s *sender) Send(r *backend.CallResourceResponse) error { s.res = r; return nil }

func TestResources(t *testing.T) {
	srv, calls := fakeKet(t, map[string]http.HandlerFunc{
		"GET /api/v1/projects/prj_1/insights": reply(200, `{"insights":[{"id":"ins_1","name":"Orders","query":{"kind":"sql","params":
			{"plan":{"type":"String","default":"pro"},"n":{"type":"UInt8"}}}},{"id":"ins_2","name":"Views","query":{"kind":"trends"}}]}`),
		"GET /api/v1/environments/env_1/schema": reply(401, `{"title":"invalid key","code":"unauthenticated"}`),
	})
	d := source(t, srv.URL, `{"envId":"env_1","projectId":"prj_1"}`)

	var s sender
	if err := d.CallResource(context.Background(), &backend.CallResourceRequest{Method: "GET", Path: "insights", URL: "insights?q=ord"}, &s); err != nil {
		t.Fatal(err)
	}
	want := `[{"id":"ins_1","name":"Orders","kind":"sql","params":[{"name":"n","type":"UInt8","default":null},{"name":"plan","type":"String","default":"pro"}]},{"id":"ins_2","name":"Views","kind":"trends","params":[]}]`
	if got := strings.TrimSpace(string(s.res.Body)); got != want {
		t.Errorf("insights %s", got)
	}
	if q := calls()[0].query["q"]; q != "ord" {
		t.Errorf("search %q", q)
	}
	if err := d.CallResource(context.Background(), &backend.CallResourceRequest{Method: "GET", Path: "schema", URL: "schema"}, &s); err != nil {
		t.Fatal(err)
	}
	if s.res.Status != http.StatusBadGateway || !strings.Contains(string(s.res.Body), "invalid key") {
		t.Errorf("schema %d %s", s.res.Status, s.res.Body)
	}
}

// The Ops the plugin calls exist and take what it sends.
func TestContract(t *testing.T) {
	s := spec(t)

	frame, ok := s.Paths["/api/v1/environments/{env_id}/insights/frame"]["post"]
	if !ok {
		t.Fatal("insights.frame is gone")
	}
	props := frame.RequestBody.Content["application/json"].Schema.Properties
	raw, _ := json.Marshal(frameInput{InsightID: "i", KetQL: "q", Params: map[string]any{"a": 1}, Timezone: "UTC", Shape: "wide"})
	var sent map[string]any
	_ = json.Unmarshal(raw, &sent)
	for k := range sent {
		if _, ok := props[k]; !ok {
			t.Errorf("insights.frame does not take %q", k)
		}
	}

	for path, params := range map[string][]string{
		"/api/v1/projects/{project_id}/annotations": {"env_id", "from", "to", "scope", "kinds", "tags", "q", "limit", "after"},
		"/api/v1/projects/{project_id}/insights":    {"q", "limit"},
		"/api/v1/environments/{env_id}/schema":      {},
		"/api/v1/environments/{env_id}":             {},
	} {
		op, ok := s.Paths[path]["get"]
		if !ok {
			t.Errorf("GET %s is gone", path)
		}
		for _, name := range params {
			if !slices.ContainsFunc(op.Parameters, func(p parameter) bool { return p.Name == name }) {
				t.Errorf("GET %s does not take %q", path, name)
			}
		}
	}
}
