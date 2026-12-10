package ket

import (
	"context"
	"net/http"
	"sync/atomic"
)

// TraceInjector adds the trace context of ctx (the W3C traceparent and tracestate of the active span) to the
// headers of a request.
type TraceInjector func(ctx context.Context, h http.Header)

var traceInjector atomic.Pointer[TraceInjector]

// SetTraceInjector makes the SDK's synchronous Ket calls (remote flag evaluation) carry the caller's trace
// context, so Ket's request trace joins the caller's trace (docs/plan/21 §6.5). ketotel.Init sets it; nil removes
// it. Batched event flushes never carry one.
func SetTraceInjector(f TraceInjector) {
	if f == nil {
		traceInjector.Store(nil)
		return
	}
	traceInjector.Store(&f)
}

// TraceHeaders returns the trace headers the SDK would send for ctx (empty without an injector or a span).
func TraceHeaders(ctx context.Context) http.Header {
	h := http.Header{}
	injectTrace(ctx, h)
	return h
}

func injectTrace(ctx context.Context, h http.Header) {
	if f := traceInjector.Load(); f != nil {
		(*f)(ctx, h)
	}
}
