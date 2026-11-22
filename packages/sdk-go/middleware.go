package ket

import (
	"bufio"
	"context"
	"io"
	"net"
	"net/http"
	"sync"
)

// Request is what Middleware knows about one request: who it is for, and the flags read while serving it
// ($active_flags on its crashes, 05 §7.1).
type Request struct {
	DistinctID  string
	AnonymousID string
	SessionID   string
	Request     *http.Request

	mu    sync.Mutex
	flags map[string]string
}

const maxActiveFlags = 50

func (r *Request) read(key, variant string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.flags[key]; ok || len(r.flags) < maxActiveFlags {
		if r.flags == nil {
			r.flags = map[string]string{}
		}
		r.flags[key] = variant
	}
}

func (r *Request) activeFlags() map[string]string {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make(map[string]string, len(r.flags))
	for k, v := range r.flags {
		out[k] = v
	}
	return out
}

type requestKey struct{}

// WithRequest returns a context carrying r, for code outside Middleware (jobs, other routers).
func WithRequest(ctx context.Context, r *Request) context.Context {
	return context.WithValue(ctx, requestKey{}, r)
}

// RequestFrom returns the Request of ctx, or nil.
func RequestFrom(ctx context.Context) *Request { return requestFrom(ctx) }

func requestFrom(ctx context.Context) *Request {
	if ctx == nil {
		return nil
	}
	r, _ := ctx.Value(requestKey{}).(*Request)
	return r
}

// Identity names the user of a request, for Middleware.
type Identity struct {
	DistinctID  string
	AnonymousID string
	SessionID   string
}

// Middleware wraps an http.Handler: it puts a Request (the user from identify, which may be nil) in the request
// context, so CaptureCtx, flag reads and crashes are attributed to it, and it reports a handler panic as a
// fatal crash with the request's method, path, user, session and active flags, answering 500 when nothing was
// written yet and aborting the response (panic(http.ErrAbortHandler)) when it was. http.ErrAbortHandler panics
// pass through.
func (c *Client) Middleware(next http.Handler, identify func(*http.Request) Identity) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rq := &Request{Request: r}
		if identify != nil {
			id := identify(r)
			rq.DistinctID, rq.AnonymousID, rq.SessionID = id.DistinctID, id.AnonymousID, id.SessionID
		}
		ctx := WithRequest(r.Context(), rq)
		r = r.WithContext(ctx)
		rq.Request = r
		tw := &trackWriter{ResponseWriter: w}
		defer func() {
			v := recover()
			if v == nil {
				return
			}
			if isAbort(v) {
				panic(v)
			}
			c.crash(ctx, panicExceptions(v), false, CrashOptions{Level: "fatal"}, 3)
			if tw.wrote { // abort the connection: ending normally would pass a truncated body off as complete
				panic(http.ErrAbortHandler)
			}
			http.Error(w, http.StatusText(http.StatusInternalServerError), http.StatusInternalServerError)
		}()
		next.ServeHTTP(tw, r)
	})
}

type trackWriter struct {
	http.ResponseWriter
	wrote bool
}

func (t *trackWriter) WriteHeader(code int) { t.wrote = true; t.ResponseWriter.WriteHeader(code) }
func (t *trackWriter) Write(b []byte) (int, error) {
	t.wrote = true
	return t.ResponseWriter.Write(b)
}

// Flush and Hijack keep the w.(http.Flusher) / w.(http.Hijacker) assertions of SSE and websocket handlers working.
func (t *trackWriter) Flush() {
	t.wrote = true
	_ = http.NewResponseController(t.ResponseWriter).Flush()
}

func (t *trackWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, rw, err := http.NewResponseController(t.ResponseWriter).Hijack()
	if err == nil {
		t.wrote = true
	}
	return conn, rw, err
}

// ReadFrom keeps sendfile: io.Copy reaches the underlying writer's io.ReaderFrom.
func (t *trackWriter) ReadFrom(r io.Reader) (int64, error) {
	t.wrote = true
	return io.Copy(t.ResponseWriter, r)
}

// Unwrap lets http.ResponseController reach the underlying writer (Flush, Hijack, deadlines).
func (t *trackWriter) Unwrap() http.ResponseWriter { return t.ResponseWriter }

// CaptureCtx is Capture with DistinctID, AnonymousID and SessionID taken from the Request of ctx when unset.
func (c *Client) CaptureCtx(ctx context.Context, e Capture) {
	if rq := requestFrom(ctx); rq != nil {
		if e.DistinctID == "" && e.AnonymousID == "" {
			e.DistinctID, e.AnonymousID = rq.DistinctID, rq.AnonymousID
		}
		if e.SessionID == "" {
			e.SessionID = rq.SessionID
		}
	}
	c.Capture(e)
}
