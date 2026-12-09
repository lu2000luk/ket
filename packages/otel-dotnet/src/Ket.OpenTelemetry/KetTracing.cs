// One-call OpenTelemetry for .NET services sending to Ket (plan 21 §6.4).
using System.Net.Http.Headers;
using System.Text.Json;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Exporter;
using OpenTelemetry.Logs;
using OpenTelemetry.Resources;
using OpenTelemetry.Trace;

namespace Ket.OpenTelemetry;

/// <summary>Options of <see cref="KetTracingExtensions.AddKetTracing"/>; unset values come from the environment.</summary>
public sealed class KetTracingOptions
{
    /// <summary>The secret key (default <c>KET_SECRET_KEY</c>, then <c>KET_KEY</c>).</summary>
    public string? Key { get; set; }
    /// <summary>Ket's base URL (default <c>KET_HOST</c>).</summary>
    public string? Host { get; set; }
    /// <summary><c>service.name</c> (default the key's client from the env settings).</summary>
    public string? Service { get; set; }
    public string? Version { get; set; }
    public string? Environment { get; set; }
    /// <summary>Root sampling ratio 0..1 (default the env's <c>tracing.sample</c>).</summary>
    public double? Sample { get; set; }
    /// <summary><c>false</c> turns tracing off.</summary>
    public bool Tracing { get; set; } = true;
    /// <summary>Reads the env's tracing settings from <c>GET /f/v1/bootstrap</c> once at startup.</summary>
    public bool UseEnvSettings { get; set; } = true;
    /// <summary>Exports <c>ILogger</c> records too.</summary>
    public bool Logs { get; set; } = true;
    /// <summary>The handler of the bootstrap read (tests).</summary>
    public HttpMessageHandler? BootstrapHandler { get; set; }
}

/// <summary>What <see cref="KetTracingExtensions.AddKetTracing"/> configures.</summary>
public sealed record KetTracingSettings(string Endpoint, string Authorization, double Sample, IReadOnlyDictionary<string, object> Resource);

public static class KetTracing
{
    public const string Version = "0.1.0";

    /// <summary>The settings for these options, or null when tracing is off (<c>Tracing = false</c>,
    /// <c>OTEL_SDK_DISABLED=true</c>, no key or host, or the env's <c>enabled: false</c>).</summary>
    public static KetTracingSettings? Resolve(KetTracingOptions o)
    {
        var key = o.Key ?? Env("KET_SECRET_KEY") ?? Env("KET_KEY");
        var host = (o.Host ?? Env("KET_HOST"))?.TrimEnd('/');
        if (!o.Tracing || string.Equals(Env("OTEL_SDK_DISABLED"), "true", StringComparison.OrdinalIgnoreCase)
            || key is null || string.IsNullOrEmpty(host))
            return null;

        JsonElement? env = o.UseEnvSettings ? EnvSettings(host, key, o.BootstrapHandler) : null;
        if (env is { } e && e.TryGetProperty("enabled", out var en) && en.ValueKind == JsonValueKind.False)
            return null;

        var sample = o.Sample
            ?? (env is { } s && s.TryGetProperty("sample", out var sv) && sv.TryGetDouble(out var d) ? d : 1.0);
        var service = o.Service
            ?? (env is { } v && v.TryGetProperty("service", out var sn) && sn.ValueKind == JsonValueKind.String ? sn.GetString() : null);

        var res = new Dictionary<string, object>
        {
            ["telemetry.distro.name"] = "Ket.OpenTelemetry",
            ["telemetry.distro.version"] = Version,
            ["ket.source"] = "sdk:dotnet",
        };
        if (!string.IsNullOrEmpty(service)) res["service.name"] = service;
        if (!string.IsNullOrEmpty(o.Version)) res["service.version"] = o.Version;
        if (!string.IsNullOrEmpty(o.Environment)) res["deployment.environment.name"] = o.Environment;
        return new KetTracingSettings(host + "/otlp/v1", "Bearer " + key, sample, res);
    }

    /// <summary>The env's tracing settings from <c>GET /f/v1/bootstrap</c> (null when Ket cannot be reached).</summary>
    public static JsonElement? EnvSettings(string host, string key, HttpMessageHandler? handler = null)
    {
        try
        {
            using var http = handler is null ? new HttpClient() : new HttpClient(handler, false);
            http.Timeout = TimeSpan.FromSeconds(5);
            using var req = new HttpRequestMessage(HttpMethod.Get, host + "/f/v1/bootstrap");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
            using var resp = http.Send(req);
            if (!resp.IsSuccessStatusCode) return null;
            using var doc = JsonDocument.Parse(resp.Content.ReadAsStream());
            return doc.RootElement.TryGetProperty("tracing", out var t) && t.ValueKind == JsonValueKind.Object ? t.Clone() : null;
        }
        catch (Exception)
        {
            return null;
        }
    }

    internal static string? Env(string name) => System.Environment.GetEnvironmentVariable(name) is { Length: > 0 } v ? v : null;
}

public static class KetTracingExtensions
{
    /// <summary>
    /// Adds OpenTelemetry tracing (ASP.NET Core, HttpClient, SqlClient, EF Core) and logging exported to Ket's OTLP
    /// receiver with the secret key, the 21 §6.1 resource and a parent-based ratio sampler from the env's settings.
    /// <c>OTEL_*</c> variables still win.
    /// </summary>
    public static IServiceCollection AddKetTracing(this IServiceCollection services, Action<KetTracingOptions>? configure = null)
    {
        var o = new KetTracingOptions();
        configure?.Invoke(o);
        var s = KetTracing.Resolve(o);
        if (s is null) return services;

        var otel = services.AddOpenTelemetry()
            .ConfigureResource(r =>
            {
                r.Clear().AddTelemetrySdk().AddAttributes(s.Resource);
                // OTEL_SERVICE_NAME and OTEL_RESOURCE_ATTRIBUTES win over Ket's attributes
                r.AddEnvironmentVariableDetector();
            })
            .WithTracing(t =>
            {
                if (KetTracing.Env("OTEL_TRACES_SAMPLER") is null)
                    t.SetSampler(new ParentBasedSampler(new TraceIdRatioBasedSampler(s.Sample)));
                t.AddAspNetCoreInstrumentation()
                    .AddHttpClientInstrumentation()
                    .AddSqlClientInstrumentation()
                    .AddEntityFrameworkCoreInstrumentation()
                    .AddOtlpExporter(e => Exporter(e, s, "traces"));
            });
        if (o.Logs) otel.WithLogging(l => l.AddOtlpExporter(e => Exporter(e, s, "logs")));
        return services;
    }

    private static void Exporter(OtlpExporterOptions e, KetTracingSettings s, string signal)
    {
        e.Protocol = OtlpExportProtocol.HttpProtobuf;
        var up = signal.ToUpperInvariant();
        if (KetTracing.Env($"OTEL_EXPORTER_OTLP_{up}_ENDPOINT") is null && KetTracing.Env("OTEL_EXPORTER_OTLP_ENDPOINT") is null)
            e.Endpoint = new Uri($"{s.Endpoint}/{signal}");
        if (KetTracing.Env($"OTEL_EXPORTER_OTLP_{up}_HEADERS") is null && KetTracing.Env("OTEL_EXPORTER_OTLP_HEADERS") is null)
            e.Headers = "authorization=" + s.Authorization;
    }
}
