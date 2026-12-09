package dev.ket.otel;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import io.opentelemetry.sdk.OpenTelemetrySdk;
import io.opentelemetry.sdk.autoconfigure.AutoConfiguredOpenTelemetrySdk;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** The extension against a mock Ket (bootstrap + OTLP receiver), loaded through the SDK's autoconfigure SPI. */
class KetOtelCustomizerTest {
    record Req(String method, String path, String auth, byte[] body) {}

    HttpServer srv;
    final List<Req> got = new CopyOnWriteArrayList<>();
    volatile String tracing = "{\"enabled\":true,\"sample\":0.5,\"service\":\"billing\"}";

    @BeforeEach
    void start() throws Exception {
        srv = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        srv.createContext("/", x -> {
            got.add(new Req(x.getRequestMethod(), x.getRequestURI().getPath(), x.getRequestHeaders().getFirst("authorization"), x.getRequestBody().readAllBytes()));
            byte[] out = x.getRequestMethod().equals("GET")
                    ? ("{\"consent_mode\":\"opt_out\",\"tracing\":" + tracing + "}").getBytes(StandardCharsets.UTF_8)
                    : new byte[0];
            x.sendResponseHeaders(200, out.length == 0 ? -1 : out.length);
            if (out.length > 0) x.getResponseBody().write(out);
            x.close();
        });
        srv.start();
    }

    @AfterEach
    void stop() {
        srv.stop(0);
        System.clearProperty("ket.key");
        System.clearProperty("ket.host");
        System.clearProperty("ket.sample");
        System.clearProperty("ket.version");
        System.clearProperty("ket.environment");
    }

    String host() {
        return "http://127.0.0.1:" + srv.getAddress().getPort();
    }

    @Test
    void propertiesFromTheBootstrap() {
        Map<String, String> sys = Map.of("ket.key", "ket_sk_1", "ket.host", host() + "/", "ket.version", "1.2.3");
        Map<String, String> p = KetOtelCustomizer.properties(sys::get, n -> null);
        assertEquals(host() + "/otlp", p.get("otel.exporter.otlp.endpoint"));
        assertEquals("authorization=Bearer ket_sk_1", p.get("otel.exporter.otlp.headers"));
        assertEquals("http/protobuf", p.get("otel.exporter.otlp.protocol"));
        assertEquals("parentbased_traceidratio", p.get("otel.traces.sampler"));
        assertEquals("0.5", p.get("otel.traces.sampler.arg"));
        assertEquals("billing", p.get("otel.service.name"));
        assertTrue(p.get("otel.resource.attributes").contains("ket.source=sdk:java"));
        assertTrue(p.get("otel.resource.attributes").contains("service.version=1.2.3"));
        assertEquals("/f/v1/bootstrap", got.get(0).path());
        assertEquals("Bearer ket_sk_1", got.get(0).auth());
    }

    @Test
    void off() {
        assertTrue(KetOtelCustomizer.properties(n -> null, n -> null).isEmpty());
        Map<String, String> env = Map.of("KET_SECRET_KEY", "k", "KET_HOST", host(), "KET_TRACING", "false");
        assertTrue(KetOtelCustomizer.properties(n -> null, env::get).isEmpty());
        tracing = "{\"enabled\":false}";
        Map<String, String> on = Map.of("KET_SECRET_KEY", "k", "KET_HOST", host());
        assertEquals(Map.of("otel.sdk.disabled", "true"), KetOtelCustomizer.properties(n -> null, on::get));
        // Ket unreachable: the defaults
        Map<String, String> down = Map.of("KET_SECRET_KEY", "k", "KET_HOST", "http://127.0.0.1:9");
        assertEquals("1.0", KetOtelCustomizer.properties(n -> null, down::get).get("otel.traces.sampler.arg"));
    }

    @Test
    void smokeASpanWithTheResourceReachesTheOtlpEndpoint() {
        System.setProperty("ket.key", "ket_sk_smoke");
        System.setProperty("ket.host", host());
        System.setProperty("ket.sample", "1.0");
        System.setProperty("ket.version", "2.0.0");
        System.setProperty("ket.environment", "test");
        OpenTelemetrySdk sdk = AutoConfiguredOpenTelemetrySdk.builder().build().getOpenTelemetrySdk();
        try {
            sdk.getTracer("smoke").spanBuilder("checkout.pay").startSpan().end();
            sdk.getSdkTracerProvider().forceFlush().join(10, TimeUnit.SECONDS);
        } finally {
            sdk.close();
        }
        Req post = got.stream().filter(r -> r.method().equals("POST") && r.path().equals("/otlp/v1/traces")).findFirst().orElse(null);
        assertNotNull(post);
        assertEquals("Bearer ket_sk_smoke", post.auth());
        String body = new String(post.body(), StandardCharsets.ISO_8859_1);
        for (String s : List.of("checkout.pay", "service.version", "2.0.0", "deployment.environment.name", "ket.source", "sdk:java", "billing"))
            assertTrue(body.contains(s), s);
    }
}
