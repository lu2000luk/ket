// The backend of the Ket data source: Grafana starts it as gpx_ket and talks to it over gRPC.
package main

import (
	"os"

	"github.com/grafana/grafana-plugin-sdk-go/backend/datasource"
	"github.com/grafana/grafana-plugin-sdk-go/backend/log"

	"ket.dev/grafana-datasource/pkg/plugin"
)

func main() {
	if err := datasource.Manage("ket-ket-datasource", plugin.New, datasource.ManageOpts{}); err != nil {
		log.DefaultLogger.Error(err.Error())
		os.Exit(1)
	}
}
