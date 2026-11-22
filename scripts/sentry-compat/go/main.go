// Sends go-exception and go-message to SENTRY_DSN (set by ../record.mjs --family go or ../smoke.mjs --sdk go);
// prints one `event_id=<hex>` line per event for the smoke.
package main

import (
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/getsentry/sentry-go"
)

func main() {
	err := sentry.Init(sentry.ClientOptions{
		Dsn:         os.Getenv("SENTRY_DSN"),
		Release:     "app@1.2.3",
		Environment: "staging",
		ServerName:  "recorder", // keep the recording machine's hostname out of the fixtures
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "sentry.Init:", err)
		os.Exit(1)
	}
	sentry.ConfigureScope(func(s *sentry.Scope) {
		s.SetUser(sentry.User{ID: "u_123", Email: "a@example.com", IPAddress: "10.0.0.1"})
		s.SetTag("region", "eu-west")
		s.AddBreadcrumb(&sentry.Breadcrumb{Category: "auth", Message: "user signed in", Level: sentry.LevelInfo}, 100)
	})

	cause := errors.New("database connection refused")
	printID(sentry.CaptureException(fmt.Errorf("failed to load dashboard: %w", cause)))
	if !sentry.Flush(5 * time.Second) {
		os.Exit(1)
	}
	printID(sentry.CaptureMessage("hello"))
	if !sentry.Flush(5 * time.Second) {
		os.Exit(1)
	}
}

func printID(id *sentry.EventID) {
	if id == nil {
		fmt.Fprintln(os.Stderr, "event dropped by the SDK")
		os.Exit(1)
	}
	fmt.Printf("event_id=%s\n", *id)
}
