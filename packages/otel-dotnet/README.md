# Ket.OpenTelemetry

One-call OpenTelemetry for .NET services sending traces and logs to Ket (plan 21 §6.4).

```csharp
builder.Services.AddKetTracing(o => { o.Key = "ket_sk_..."; o.Host = "https://ket.example.com"; });
```

With no options it reads `KET_SECRET_KEY` (or `KET_KEY`) and `KET_HOST`. It reads the env's tracing settings from
`GET /f/v1/bootstrap` once (`enabled`, `sample`, the key's client as `service.name`), adds the ASP.NET Core,
HttpClient, SqlClient and EF Core instrumentations, exports spans and `ILogger` records over OTLP/HTTP protobuf to
`<host>/otlp/v1/{traces,logs}` with the key, and sets the 21 §6.1 resource (`ket.source=sdk:dotnet`) and a
parent-based ratio sampler. `OTEL_*` variables win; `OTEL_SDK_DISABLED=true` or `o.Tracing = false` turns it off.

Zero-code: the upstream automatic instrumentation (`OTEL_DOTNET_AUTO_*`) works with the same endpoint and header:
`OTEL_EXPORTER_OTLP_ENDPOINT=<host>/otlp/v1`, `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`,
`OTEL_EXPORTER_OTLP_HEADERS=authorization=Bearer ket_sk_...`, `OTEL_RESOURCE_ATTRIBUTES=ket.source=sdk:dotnet`.

Tests: `dotnet test test/Ket.OpenTelemetry.Tests` (.NET 10 SDK, `mise.toml`).
