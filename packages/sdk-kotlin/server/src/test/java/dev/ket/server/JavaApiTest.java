package dev.ket.server;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import dev.ket.flags.FlagResult;
import dev.ket.flags.FlagType;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** The public API as a Java caller sees it: it has to compile and run from plain Java. */
class JavaApiTest {
    private static final String RULES = "{\"v\":1,\"version\":3,\"flags\":[{\"key\":\"beta\",\"id\":\"flg_beta\",\"fv\":1,"
            + "\"type\":\"boolean\",\"salt\":\"s\",\"enabled\":true,\"variants\":[[\"off\",false],[\"on\",true]],\"off\":\"off\","
            + "\"prereq\":[],\"targets\":[],\"rules\":[{\"id\":\"r1\",\"if\":[\"==\",[\"v\",\"user.props.plan\"],\"pro\"],"
            + "\"serve\":\"on\"}],\"default\":{\"serve\":\"off\"},\"bucketBy\":\"user\",\"track\":true,\"locality\":\"local\","
            + "\"exp\":null}],\"sets\":{},\"regex\":{},\"segments\":{}}";

    @Test
    void usableFromJava() throws Exception {
        List<String> urls = new ArrayList<>();
        HttpTransport http = new HttpTransport() {
            @Override
            public HttpResponse request(String method, String url, Map<String, String> headers, byte[] body, long timeoutMs) {
                urls.add(url);
                return new HttpResponse(200, Collections.emptyMap(), "{}".getBytes(StandardCharsets.UTF_8));
            }

            @Override
            public StreamResponse stream(String url, Map<String, String> headers, long timeoutMs) throws IOException {
                throw new IOException("no stream in this test");
            }
        };
        Path rules = Files.createTempFile("ket-rules", ".json");
        Files.write(rules, RULES.getBytes(StandardCharsets.UTF_8));
        IdentitySecret secret = new IdentitySecret("env_golden", "kid_golden", "ket_idsec_golden_0123456789abcdef");

        KetServerOptions o = new KetServerOptions("https://ket.example.test");
        o.setTransport(http);
        o.setClock(() -> 1_800_000_000_000L);
        o.setFlushIntervalMs(3_600_000L);
        o.setRulesPath(rules.toString());
        o.setIdentitySecret(secret);
        o.setBeforeSend(e -> e);
        KetServer ket = new KetServer("ket_sk_test", o);
        try {
            Map<String, Object> props = new HashMap<>();
            props.put("total", 42.5);
            ket.capture("u_1", "order_paid", props);
            ket.capture("u_1", "viewed");
            Capture c = new Capture("signup");
            c.setAnonymousId("anon_1");
            c.setTimestamp(1_799_999_999_000L);
            ket.capture(c);
            ket.identify("u_1");
            ket.alias("u_2", "u_1");
            ket.group("u_1", "company", "acme");

            Map<String, Object> ctx = Map.of("user", Map.of("appId", "u_1", "props", Map.of("plan", "pro")));
            KetFlags flags = ket.getFlags();
            assertTrue(flags.isReady());
            assertTrue(flags.getBool(ctx, "beta", false));
            assertEquals("x", flags.getString(ctx, "beta", "x"));
            assertEquals(5L, flags.getInt(ctx, "beta", 5L));
            FlagResult r = flags.evaluate(ctx, "beta", false);
            assertEquals("TARGETING_MATCH", r.getReason());
            assertEquals("on", r.getVariant());
            assertEquals("TYPE_MISMATCH", flags.evaluate(ctx, "beta", "d", FlagType.of("string")).getErrorCode());
            assertTrue(flags.evaluateAll(ctx).containsKey("beta"));

            String golden = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtpZF9nb2xkZW4ifQ."
                    + "eyJzdWIiOiJ1c2VyXzQyIiwiZW52IjoiZW52X2dvbGRlbiIsImlhdCI6MTc5NTE2ODgwMCwiZXhwIjoxNzk1MTcyNDAwLCJraWQiOiJraWRfZ29sZGVuIn0."
                    + "VenI7eL8xPm6_a8-IRXLSwtF0g4vcK8XPhmKg94vRSQ";
            assertEquals(golden, UserTokens.mint(secret, "user_42", 3600, 1_795_168_800L));
            assertEquals(golden, ket.mintUserToken("user_42", 3600, 1_795_168_800L));

            ket.flush();
            assertEquals(1, urls.stream().filter(u -> u.endsWith("/i/v1/batch")).count());
        } finally {
            ket.shutdown();
            Files.delete(rules);
        }
    }
}
