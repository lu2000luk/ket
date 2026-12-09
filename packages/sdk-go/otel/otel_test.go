package ketotel

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"go.opentelemetry.io/otel"
	coltracepb "go.opentelemetry.io/proto/otlp/collector/trace/v1"
	"google.golang.org/protobuf/proto"

	ket "ket.dev/go"
)

type got struct {
	mu    sync.Mutex
	paths []string
	auth  []string
	spans []*coltracepb.ExportTraceServiceRequest
}

// a mock Ket: the bootstrap with tracing on and an OTLP/HTTP receiver (protobuf, the Go exporter's default)
func mockKet(t *testing.T, enabled bool) (*httptest.Server, *got) {
	g := &got{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		g.mu.Lock()
		defer g.mu.Unlock()
		g.paths = append(g.paths, r.URL.Path)
		g.auth = append(g.auth, r.Header.Get("Authorization"))
		switch r.URL.Path {
		case "/f/v1/bootstrap":
			if enabled {
				_, _ = io.WriteString(w, `{"tracing":{"enabled":true,"sample":1,"service":"checkout"}}`)
			} else {
				_, _ = io.WriteString(w, `{"tracing":{"enabled":false}}`)
			}
		case "/otlp/v1/traces":
			m := &coltracepb.ExportTraceServiceRequest{}
			if err := proto.Unmarshal(b, m); err != nil {
				t.Errorf("otlp body: %v", err)
			}
			g.spans = append(g.spans, m)
			w.Header().Set("Content-Type", "application/x-protobuf")
		default:
			w.Header().Set("Content-Type", "application/x-protobuf")
		}
	}))
	t.Cleanup(srv.Close)
	return srv, g
}

// 21 §6.4: one span with the 21 §6.1 resource attributes reaches the mock OTLP endpoint with the key; the Ket SDK's
// trace headers name the active span (21 §6.5).
func TestInitSmoke(t *testing.T) {
	srv, g := mockKet(t, true)
	ctx := context.Background()
	shutdown, err := Init(ctx, Config{Key: "ket_sk_x", Host: srv.URL, Version: "1.2.3", Environment: "production"})
	if err != nil {
		t.Fatal(err)
	}
	ctx, span := otel.Tracer("t").Start(ctx, "work")
	tp := ket.TraceHeaders(ctx).Get("Traceparent")
	want := "00-" + span.SpanContext().TraceID().String() + "-" + span.SpanContext().SpanID().String() + "-01"
	span.End()
	if tp != want {
		t.Fatalf("traceparent %q, want %q", tp, want)
	}
	if err := shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	if ket.TraceHeaders(ctx).Get("Traceparent") != "" {
		t.Fatal("the injector outlived shutdown")
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if len(g.spans) == 0 {
		t.Fatalf("no spans exported; paths %v", g.paths)
	}
	rs := g.spans[0].ResourceSpans[0]
	attrs := map[string]string{}
	for _, a := range rs.Resource.Attributes {
		attrs[a.Key] = a.Value.GetStringValue()
	}
	for k, v := range map[string]string{
		"service.name": "checkout", "service.version": "1.2.3", "deployment.environment.name": "production",
		"ket.source": "sdk:go", "telemetry.sdk.language": "go",
	} {
		if attrs[k] != v {
			t.Errorf("%s = %q, want %q", k, attrs[k], v)
		}
	}
	if rs.ScopeSpans[0].Spans[0].Name != "work" {
		t.Fatal("span name")
	}
	for i, p := range g.paths {
		if p == "/otlp/v1/traces" && g.auth[i] != "Bearer ket_sk_x" {
			t.Fatal("export without the key")
		}
	}
}

func TestInitOff(t *testing.T) {
	srv, g := mockKet(t, false)
	shutdown, err := Init(context.Background(), Config{Key: "ket_sk_x", Host: srv.URL})
	if err != nil || shutdown(context.Background()) != nil {
		t.Fatal(err)
	}
	if strings.Join(g.paths, ",") != "/f/v1/bootstrap" {
		t.Fatalf("the env's enabled false still exported: %v", g.paths)
	}
	if s, _ := Init(context.Background(), Config{Disabled: true, Key: "k", Host: srv.URL}); s(context.Background()) != nil {
		t.Fatal("disabled")
	}
	if s, _ := Init(context.Background(), Config{}); s(context.Background()) != nil {
		t.Fatal("no key and host")
	}
}
