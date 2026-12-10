package ket

import (
	"context"
	"net/http"
	"testing"
)

type spanKey struct{}

// 21 §6.5: a remote flag evaluation made in a span carries the injector's traceparent; the rules poll does not.
func TestTraceInjectorOnRemoteEvaluation(t *testing.T) {
	const tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
	SetTraceInjector(func(ctx context.Context, h http.Header) {
		if v, ok := ctx.Value(spanKey{}).(string); ok {
			h.Set("Traceparent", v)
		}
	})
	t.Cleanup(func() { SetTraceInjector(nil) })

	streams := make(chan *pipeStream, 10)
	h := flagServer(t, streams, payloadV1)
	c := newFlagsClient(t, h, newClock())
	ctx := context.WithValue(context.Background(), spanKey{}, tp)
	_ = c.Flags.Ready(ctx)
	<-streams
	c.Flags.String(ctx, pro, "remote", "x")
	ev := h.on("/f/v1/evaluate")
	if len(ev) != 1 || ev[0].header.Get("Traceparent") != tp {
		t.Fatalf("evaluate without the traceparent: %v", ev)
	}
	for _, r := range h.on("/f/v1/rules") {
		if r.header.Get("Traceparent") != "" {
			t.Fatal("the rules poll carried a traceparent")
		}
	}
	if TraceHeaders(ctx).Get("Traceparent") != tp || TraceHeaders(context.Background()).Get("Traceparent") != "" {
		t.Fatal("TraceHeaders")
	}
}
