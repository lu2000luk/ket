// Sends dotnet-exception to SENTRY_DSN (set by ../record.mjs --family dotnet or ../smoke.mjs --sdk dotnet);
// prints an `event_id=<hex>` line for the smoke.
using Sentry;

using (SentrySdk.Init(o =>
{
    o.Dsn = Environment.GetEnvironmentVariable("SENTRY_DSN");
    o.Release = "app@1.2.3";
    o.Environment = "staging";
    o.ServerName = "recorder"; // keep the recording machine's hostname out of the fixtures
}))
{
    SentrySdk.ConfigureScope(s =>
    {
        s.User = new SentryUser { Id = "u_123", Email = "a@example.com", IpAddress = "10.0.0.1" };
        s.SetTag("region", "eu-west");
    });
    SentrySdk.AddBreadcrumb("user signed in", "auth");
    try
    {
        try
        {
            throw new IOException("database connection refused");
        }
        catch (IOException a)
        {
            throw new InvalidOperationException("failed to load dashboard", a);
        }
    }
    catch (Exception b)
    {
        Console.WriteLine($"event_id={SentrySdk.CaptureException(b)}");
    }
    await SentrySdk.FlushAsync(TimeSpan.FromSeconds(5));
}
