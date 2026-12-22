package plugin

import (
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/grafana/grafana-plugin-sdk-go/backend"
)

// Settings are the data source's settings; zero numbers mean the default.
type Settings struct {
	EnvID                string `json:"envId"`
	ProjectID            string `json:"projectId"`
	TimeoutSeconds       int    `json:"timeout"` // Grafana's own key for the HTTP timeout
	MaxResponseMB        int    `json:"maxResponseMB"`
	MaxConcurrentQueries int    `json:"maxConcurrentQueries"`

	url    string
	apiKey string
}

var idPattern = regexp.MustCompile(`^(env|prj)_[0-9a-z]+$`)

func loadSettings(s backend.DataSourceInstanceSettings) (Settings, error) {
	var out Settings
	if len(s.JSONData) > 0 {
		if err := json.Unmarshal(s.JSONData, &out); err != nil {
			return out, fmt.Errorf("the data source's jsonData does not parse: %w", err)
		}
	}

	out.EnvID, out.ProjectID = strings.TrimSpace(out.EnvID), strings.TrimSpace(out.ProjectID)
	out.url = strings.TrimSuffix(strings.TrimRight(strings.TrimSpace(s.URL), "/"), "/api/v1")
	out.apiKey = strings.TrimSpace(s.DecryptedSecureJSONData["apiKey"])

	if out.url == "" {
		return out, fmt.Errorf("no Ket URL: set it in the data source settings, e.g. https://ket.example.com")
	}
	if u, err := url.Parse(out.url); err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") || u.RawQuery != "" || u.User != nil {
		return out, fmt.Errorf("the Ket URL must look like https://ket.example.com, without credentials or a query string")
	}
	if out.apiKey == "" {
		return out, fmt.Errorf("no API key: create one in Ket (Settings → API keys) with insights:read, plus sql:read and pii:read for KetQL, and paste it in the data source settings")
	}
	if out.EnvID != "" && !(idPattern.MatchString(out.EnvID) && strings.HasPrefix(out.EnvID, "env_")) {
		return out, fmt.Errorf("the environment ID must be an env_… id, or empty for a key bound to one environment")
	}
	if out.ProjectID != "" && !(idPattern.MatchString(out.ProjectID) && strings.HasPrefix(out.ProjectID, "prj_")) {
		return out, fmt.Errorf("the project ID must be a prj_… id, or empty")
	}

	for _, n := range []struct {
		name          string
		v             *int
		def, min, max int
	}{
		{"timeout (seconds)", &out.TimeoutSeconds, 60, 1, 600},
		{"maxResponseMB", &out.MaxResponseMB, 64, 1, 1024},
		{"maxConcurrentQueries", &out.MaxConcurrentQueries, 8, 1, 100},
	} {
		if *n.v == 0 {
			*n.v = n.def
		}
		if *n.v < n.min || *n.v > n.max {
			return out, fmt.Errorf("%s must be between %d and %d", n.name, n.min, n.max)
		}
	}
	return out, nil
}

func (s Settings) timeout() time.Duration { return time.Duration(s.TimeoutSeconds) * time.Second }
