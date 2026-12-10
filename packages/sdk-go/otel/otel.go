// Package ketotel is the one-call OpenTelemetry setup for Go services sending to Ket (docs/plan/21 §6.4): the
// OpenTelemetry SDK with OTLP/HTTP trace and log exporters pointed at Ket's receiver with a ket_sk_ key, the 21 §6.1
// resource attributes, a parent-based ratio sampler from the env's tracing settings, the W3C propagators, and the
// Ket SDK's trace injector so its synchronous calls join the caller's trace (21 §6.5). Standard OTEL_* variables
// still override everything.
package ketotel

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"time"

	"go.opentelemetry.io/contrib/bridges/otelslog"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/exporters/otlp/otlplog/otlploghttp"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/log/global"
	"go.opentelemetry.io/otel/propagation"
	sdklog "go.opentelemetry.io/otel/sdk/log"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"

	ket "ket.dev/go"
)

// Version is this package's version, sent as telemetry.distro.version.
const Version = "0.1.0"

// Config of Init. Key and Host default to KET_SECRET_KEY and KET_HOST.
type Config struct {
	Key  string
	Host string
	// Service is service.name; OTEL_SERVICE_NAME wins. Default: the key's client slug from the env settings, else
	// the executable's name.
	Service string
	// Version is service.version.
	Version string
	// Environment is deployment.environment.name.
	Environment string
	// Sample is the share of root traces kept (0..1); nil: the env's tracing.sample, else 1.
	Sample *float64
	// NoLogs turns the logs exporter off.
	NoLogs bool
	// NoEnvSettings skips reading the env's tracing settings from GET /f/v1/bootstrap.
	NoEnvSettings bool
	// Disabled turns tracing off whatever the env says.
	Disabled bool
}

// Settings are the env's tracing settings as the bootstrap delivers them (21 §6.1).
type Settings struct {
	Enabled bool    `json:"enabled"`
	Sample  float64 `json:"sample"`
	Service string  `json:"service"`
}

// EnvSettings reads the env's tracing settings; nil when Ket cannot be reached.
func EnvSettings(ctx context.Context, host, key string) *Settings {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(host, "/")+"/f/v1/bootstrap", nil)
	if err != nil {
		return nil
	}
	req.Header.Set("Authorization", "Bearer "+key)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	var b struct {
		Tracing *Settings `json:"tracing"`
	}
	if res.StatusCode != 200 || json.NewDecoder(res.Body).Decode(&b) != nil {
		return nil
	}
	return b.Tracing
}

func or(a ...string) string {
	for _, s := range a {
		if s != "" {
			return s
		}
	}
	return ""
}

// Init starts tracing and returns the shutdown function (flush and stop). Tracing off (Config.Disabled,
// OTEL_SDK_DISABLED=true, the env's tracing.enabled false, or no key and host) returns a no-op shutdown.
func Init(ctx context.Context, c Config) (func(context.Context) error, error) {
	noop := func(context.Context) error { return nil }
	key := or(c.Key, os.Getenv("KET_SECRET_KEY"), os.Getenv("KET_KEY"))
	host := strings.TrimRight(or(c.Host, os.Getenv("KET_HOST")), "/")
	anyEndpoint := os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT")
	if c.Disabled || os.Getenv("OTEL_SDK_DISABLED") == "true" || (host == "" && anyEndpoint == "") ||
		(key == "" && os.Getenv("OTEL_EXPORTER_OTLP_HEADERS") == "") {
		return noop, nil
	}
	var s *Settings
	if !c.NoEnvSettings && key != "" && host != "" {
		s = EnvSettings(ctx, host, key)
		if s != nil && !s.Enabled {
			return noop, nil
		}
	}

	attrs := []attribute.KeyValue{
		attribute.String("telemetry.distro.name", "ket.dev/go/otel"),
		attribute.String("telemetry.distro.version", Version),
		attribute.String("ket.source", "sdk:go"),
	}
	svc := c.Service
	if svc == "" && s != nil {
		svc = s.Service
	}
	if svc != "" {
		attrs = append(attrs, attribute.String("service.name", svc))
	}
	if c.Version != "" {
		attrs = append(attrs, attribute.String("service.version", c.Version))
	}
	if c.Environment != "" {
		attrs = append(attrs, attribute.String("deployment.environment.name", c.Environment))
	}
	// later options win: OTEL_RESOURCE_ATTRIBUTES and OTEL_SERVICE_NAME over Ket's attributes
	res, err := resource.New(ctx,
		resource.WithTelemetrySDK(), resource.WithHost(), resource.WithProcessExecutableName(),
		resource.WithProcessRuntimeName(), resource.WithProcessRuntimeVersion(),
		resource.WithAttributes(attrs...), resource.WithFromEnv())
	if err != nil && res == nil {
		return noop, err
	}

	headers := map[string]string{}
	if os.Getenv("OTEL_EXPORTER_OTLP_HEADERS") == "" {
		headers["Authorization"] = "Bearer " + key
	}
	topts := []otlptracehttp.Option{otlptracehttp.WithHeaders(headers)}
	if anyEndpoint == "" && os.Getenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT") == "" {
		topts = append(topts, otlptracehttp.WithEndpointURL(host+"/otlp/v1/traces"))
	}
	texp, err := otlptracehttp.New(ctx, topts...)
	if err != nil {
		return noop, err
	}
	popts := []sdktrace.TracerProviderOption{sdktrace.WithBatcher(texp), sdktrace.WithResource(res)}
	if os.Getenv("OTEL_TRACES_SAMPLER") == "" {
		ratio := 1.0
		if c.Sample != nil {
			ratio = *c.Sample
		} else if s != nil {
			ratio = s.Sample
		}
		popts = append(popts, sdktrace.WithSampler(sdktrace.ParentBased(sdktrace.TraceIDRatioBased(ratio))))
	}
	tp := sdktrace.NewTracerProvider(popts...)
	otel.SetTracerProvider(tp)
	otel.SetTextMapPropagator(propagation.NewCompositeTextMapPropagator(propagation.TraceContext{}, propagation.Baggage{}))
	shutdowns := []func(context.Context) error{tp.Shutdown}

	if !c.NoLogs {
		lopts := []otlploghttp.Option{otlploghttp.WithHeaders(headers)}
		if anyEndpoint == "" && os.Getenv("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT") == "" {
			lopts = append(lopts, otlploghttp.WithEndpointURL(host+"/otlp/v1/logs"))
		}
		lexp, err := otlploghttp.New(ctx, lopts...)
		if err != nil {
			_ = tp.Shutdown(ctx)
			return noop, err
		}
		lp := sdklog.NewLoggerProvider(sdklog.WithProcessor(sdklog.NewBatchProcessor(lexp)), sdklog.WithResource(res))
		global.SetLoggerProvider(lp)
		shutdowns = append(shutdowns, lp.Shutdown)
	}

	ket.SetTraceInjector(func(ctx context.Context, h http.Header) {
		otel.GetTextMapPropagator().Inject(ctx, propagation.HeaderCarrier(h))
	})
	return func(ctx context.Context) error {
		ket.SetTraceInjector(nil)
		var errs []error
		for _, f := range shutdowns {
			errs = append(errs, f(ctx))
		}
		return errors.Join(errs...)
	}, nil
}

// Logger is a log/slog logger that sends its records through the OTel logs bridge (with the active span's ids).
func Logger(name string) *slog.Logger { return otelslog.NewLogger(name) }
