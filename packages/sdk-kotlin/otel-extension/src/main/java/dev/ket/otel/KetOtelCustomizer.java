package dev.ket.otel;

import io.opentelemetry.sdk.autoconfigure.spi.AutoConfigurationCustomizer;
import io.opentelemetry.sdk.autoconfigure.spi.AutoConfigurationCustomizerProvider;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Points the OpenTelemetry Java agent (or the autoconfigured SDK) at Ket (plan 21 §6.4): OTLP/HTTP to
 * {@code <host>/otlp/v1} with the secret key, the 21 §6.1 resource ({@code ket.source=sdk:java}) and a parent-based
 * ratio sampler from the env's tracing settings, read once from {@code GET /f/v1/bootstrap}. The key and host come
 * from {@code -Dket.key} / {@code -Dket.host} or {@code KET_SECRET_KEY} / {@code KET_HOST}; {@code ket.service},
 * {@code ket.version}, {@code ket.environment} and {@code ket.sample} are optional. These are defaults: every
 * {@code otel.*} property or {@code OTEL_*} variable still wins.
 */
public final class KetOtelCustomizer implements AutoConfigurationCustomizerProvider {
    static final String VERSION = "0.1.0";

    @Override
    public void customize(AutoConfigurationCustomizer c) {
        c.addPropertiesSupplier(() -> properties(System::getProperty, System::getenv));
    }

    interface Lookup {
        String get(String name);
    }

    /** The agent properties for Ket; empty when tracing is off or no key and host are set. */
    static Map<String, String> properties(Lookup sys, Lookup env) {
        Map<String, String> p = new HashMap<>();
        String key = first(sys.get("ket.key"), env.get("KET_SECRET_KEY"), env.get("KET_KEY"));
        String host = first(sys.get("ket.host"), env.get("KET_HOST"));
        if (key == null || host == null || "false".equals(first(sys.get("ket.tracing"), env.get("KET_TRACING")))) return p;
        host = host.replaceAll("/+$", "");

        String boot = "false".equals(sys.get("ket.envSettings")) ? null : bootstrap(host, key);
        if (boot != null && Pattern.compile("\"enabled\"\\s*:\\s*false").matcher(boot).find()) {
            p.put("otel.sdk.disabled", "true");
            return p;
        }
        String sample = first(sys.get("ket.sample"), field(boot, "sample", "([0-9.eE+-]+)"), "1.0");
        String service = first(sys.get("ket.service"), field(boot, "service", "\"([^\"]*)\""));

        p.put("otel.exporter.otlp.protocol", "http/protobuf");
        p.put("otel.exporter.otlp.endpoint", host + "/otlp");
        p.put("otel.exporter.otlp.headers", "authorization=Bearer " + key);
        p.put("otel.traces.exporter", "otlp");
        p.put("otel.logs.exporter", "otlp");
        p.put("otel.metrics.exporter", "none");
        p.put("otel.traces.sampler", "parentbased_traceidratio");
        p.put("otel.traces.sampler.arg", sample);
        if (service != null) p.put("otel.service.name", service);
        StringBuilder attrs = new StringBuilder("ket.source=sdk:java,telemetry.distro.name=ket-otel-extension,telemetry.distro.version=" + VERSION);
        String version = sys.get("ket.version");
        String environment = sys.get("ket.environment");
        if (version != null) attrs.append(",service.version=").append(version);
        if (environment != null) attrs.append(",deployment.environment.name=").append(environment);
        p.put("otel.resource.attributes", attrs.toString());
        return p;
    }

    /** The bootstrap body (null when Ket cannot be reached). */
    static String bootstrap(String host, String key) {
        try {
            HttpURLConnection c = (HttpURLConnection) new URL(host + "/f/v1/bootstrap").openConnection();
            c.setConnectTimeout(5000);
            c.setReadTimeout(5000);
            c.setRequestProperty("authorization", "Bearer " + key);
            if (c.getResponseCode() != 200) return null;
            try (InputStream in = c.getInputStream()) {
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                in.transferTo(out);
                return out.toString(StandardCharsets.UTF_8);
            }
        } catch (Exception e) {
            return null;
        }
    }

    // shortcut: a regex over the bootstrap's flat `tracing` fields instead of a JSON parser (the agent jar carries
    // none); move to a parser if nested settings are ever needed here
    private static String field(String body, String name, String value) {
        if (body == null) return null;
        int t = body.indexOf("\"tracing\"");
        if (t < 0) return null;
        Matcher m = Pattern.compile("\"" + name + "\"\\s*:\\s*" + value).matcher(body.substring(t));
        return m.find() ? m.group(1) : null;
    }

    private static String first(String... vs) {
        for (String v : vs) if (v != null && !v.trim().isEmpty() && !"null".equals(v.toLowerCase(Locale.ROOT))) return v;
        return null;
    }
}
