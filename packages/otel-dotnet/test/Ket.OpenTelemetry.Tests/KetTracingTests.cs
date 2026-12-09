// AddKetTracing against a mock Ket (bootstrap + OTLP receiver): settings, opt-outs, and a smoke span with the
// 21 §6.1 resource exported as OTLP/HTTP protobuf.
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry.Trace;
using Xunit;

namespace Ket.OpenTelemetry.Tests;

public sealed class MockKet : IDisposable
{
    private readonly TcpListener _l = new(IPAddress.Loopback, 0);
    public readonly ConcurrentQueue<(string Method, string Path, Dictionary<string, string> Headers, byte[] Body)> Got = new();
    public string Tracing = """{"enabled":true,"sample":0.5,"service":"billing"}""";
    public string Host => $"http://127.0.0.1:{((IPEndPoint)_l.LocalEndpoint).Port}";

    public MockKet()
    {
        _l.Start();
        _ = Task.Run(async () =>
        {
            while (true)
            {
                TcpClient c;
                try { c = await _l.AcceptTcpClientAsync(); } catch { return; }
                _ = Task.Run(() => Serve(c));
            }
        });
    }

    private async Task Serve(TcpClient c)
    {
        using var _ = c;
        var s = c.GetStream();
        while (true)
        {
            var head = new StringBuilder();
            int b;
            while ((b = s.ReadByte()) >= 0)
            {
                head.Append((char)b);
                if (head.Length >= 4 && head.ToString(head.Length - 4, 4) == "\r\n\r\n") break;
            }
            if (b < 0) return;
            var lines = head.ToString().Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
            var parts = lines[0].Split(' ');
            var hs = lines.Skip(1).Select(l => l.Split(": ", 2)).ToDictionary(p => p[0].ToLowerInvariant(), p => p[1]);
            var body = new byte[hs.TryGetValue("content-length", out var n) ? int.Parse(n) : 0];
            for (var read = 0; read < body.Length;) read += await s.ReadAsync(body.AsMemory(read));
            Got.Enqueue((parts[0], parts[1], hs, body));
            var resp = parts[0] == "GET" ? Encoding.UTF8.GetBytes($$"""{"tracing":{{Tracing}}}""") : [];
            var ct = parts[0] == "GET" ? "application/json" : "application/x-protobuf";
            await s.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 200 OK\r\ncontent-type: {ct}\r\ncontent-length: {resp.Length}\r\n\r\n"));
            await s.WriteAsync(resp);
        }
    }

    public void Dispose() => _l.Stop();
}

public class KetTracingTests
{
    [Fact]
    public void Resolve_reads_the_env_settings_from_the_bootstrap()
    {
        using var ket = new MockKet();
        var s = KetTracing.Resolve(new KetTracingOptions { Key = "ket_sk_1", Host = ket.Host + "/", Version = "1.2.3" })!;
        Assert.Equal(ket.Host + "/otlp/v1", s.Endpoint);
        Assert.Equal("Bearer ket_sk_1", s.Authorization);
        Assert.Equal(0.5, s.Sample);
        Assert.Equal("billing", s.Resource["service.name"]);
        Assert.Equal("1.2.3", s.Resource["service.version"]);
        Assert.Equal("sdk:dotnet", s.Resource["ket.source"]);
        Assert.False(s.Resource.ContainsKey("deployment.environment.name"));
        Assert.True(ket.Got.TryPeek(out var r));
        Assert.Equal("/f/v1/bootstrap", r.Path);
        Assert.Equal("Bearer ket_sk_1", r.Headers["authorization"]);
    }

    [Fact]
    public void Off_when_disabled_in_code_or_the_env()
    {
        using var ket = new MockKet();
        Assert.Null(KetTracing.Resolve(new KetTracingOptions { Key = "k", Host = ket.Host, Tracing = false }));
        Assert.Null(KetTracing.Resolve(new KetTracingOptions { Host = ket.Host }));
        ket.Tracing = """{"enabled":false}""";
        Assert.Null(KetTracing.Resolve(new KetTracingOptions { Key = "k", Host = ket.Host }));
        // Ket unreachable: the defaults
        Assert.Equal(1.0, KetTracing.Resolve(new KetTracingOptions { Key = "k", Host = "http://127.0.0.1:9" })!.Sample);
    }

    [Fact]
    public void Smoke_a_span_with_the_resource_reaches_the_otlp_endpoint()
    {
        using var ket = new MockKet();
        var services = new ServiceCollection();
        services.AddKetTracing(o =>
        {
            o.Key = "ket_sk_smoke";
            o.Host = ket.Host;
            o.Version = "2.0.0";
            o.Environment = "test";
            o.Sample = 1.0;
            o.Logs = false;
        });
        services.ConfigureOpenTelemetryTracerProvider(b => b.AddSource("smoke"));
        using (var sp = services.BuildServiceProvider())
        {
            var provider = sp.GetRequiredService<TracerProvider>();
            using var src = new ActivitySource("smoke");
            using (var a = src.StartActivity("checkout.pay")) Assert.NotNull(a);
            provider.ForceFlush(10_000);
        }

        var post = ket.Got.Where(g => g.Method == "POST" && g.Path == "/otlp/v1/traces").ToList();
        Assert.Single(post);
        Assert.Equal("Bearer ket_sk_smoke", post[0].Headers["authorization"]);
        var body = Encoding.UTF8.GetString(post[0].Body);
        foreach (var s in new[] { "checkout.pay", "service.version", "2.0.0", "deployment.environment.name", "ket.source", "sdk:dotnet" })
            Assert.Contains(s, body);
    }
}
