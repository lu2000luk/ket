package ketotel

import (
	"database/sql"
	"net/http"

	"github.com/XSAM/otelsql"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	semconv "go.opentelemetry.io/otel/semconv/v1.40.0"
)

// Handler traces an HTTP server: a server span per request, continuing the caller's traceparent.
func Handler(h http.Handler, operation string) http.Handler { return otelhttp.NewHandler(h, operation) }

// Transport traces an HTTP client: a client span per request with traceparent injected (nil: the default).
func Transport(rt http.RoundTripper) http.RoundTripper {
	if rt == nil {
		rt = http.DefaultTransport
	}
	return otelhttp.NewTransport(rt)
}

// SQL opens a database/sql handle whose queries are spans (the db.system.name attribute is the driver name).
func SQL(driverName, dsn string) (*sql.DB, error) {
	return otelsql.Open(driverName, dsn, otelsql.WithAttributes(semconv.DBSystemNameKey.String(driverName)))
}
