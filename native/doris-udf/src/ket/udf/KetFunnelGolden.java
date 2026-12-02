// SPDX-License-Identifier: AGPL-3.0-only
package ket.udf;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The golden runner of the ket_funnel UDAF (docs/plan/11-analytics-backends-and-install.md section 8): reads the
 * Elixir oracle's fixture file (server/test/support/golden/doris/udf/funnel_oracle.json, Ket.Query.Funnels.Oracle.to_json/1)
 * and checks every funnel through the UDAF contract as Doris drives it: rows added to two states, one serialized
 * and deserialized into a third, merged, then getValue. Exits 1 on any mismatch. No JUnit, no dependencies.
 *
 * <p>Usage: {@code java -cp out ket.udf.KetFunnelGolden <fixture.json>}
 */
public final class KetFunnelGolden {

  private KetFunnelGolden() {}

  public static void main(String[] args) throws IOException {
    if (args.length != 1) {
      System.err.println("usage: KetFunnelGolden <fixture.json>");
      System.exit(2);
    }
    String text = new String(Files.readAllBytes(Paths.get(args[0])), StandardCharsets.UTF_8);
    List<Object> funnels = asList(new Json(text).value());
    int failed = 0;
    for (int i = 0; i < funnels.size(); i++) {
      Map<String, Object> f = asMap(funnels.get(i));
      List<Long> expected = longs(f.get("times"));
      long level = ((Number) f.get("level")).longValue();
      List<Long> got = run(f);
      if (!got.equals(expected) || got.size() != level) {
        failed++;
        System.err.println("funnel " + i + ": expected level " + level + " " + expected + ", got " + got);
      }
    }
    System.out.println("ket_funnel golden: " + (funnels.size() - failed) + "/" + funnels.size() + " match");
    System.exit(failed == 0 ? 0 : 1);
  }

  private static List<Long> run(Map<String, Object> f) throws IOException {
    KetFunnel udaf = new KetFunnel();
    long window = ((Number) f.get("window_ms")).longValue();
    byte mode = (byte) ("strict".equals(f.get("order")) ? 1 : 0);
    StringBuilder masks = new StringBuilder();
    for (Long m : longs(f.get("excl_masks"))) {
      masks.append(masks.length() == 0 ? "" : ",").append(m);
    }

    KetFunnel.State a = udaf.create();
    KetFunnel.State b = udaf.create();
    List<Object> events = asList(f.get("events"));
    for (int i = 0; i < events.size(); i++) {
      List<Long> ev = longs(events.get(i));
      udaf.add(i % 2 == 0 ? a : b, ev.get(0), ev.get(1), window, mode, masks.toString());
    }

    ByteArrayOutputStream bytes = new ByteArrayOutputStream();
    udaf.serialize(b, new DataOutputStream(bytes));
    KetFunnel.State c = udaf.create();
    udaf.deserialize(c, new DataInputStream(new ByteArrayInputStream(bytes.toByteArray())));
    udaf.merge(a, c);
    ArrayList<Long> out = udaf.getValue(a);
    udaf.destroy(a);
    return out;
  }

  @SuppressWarnings("unchecked")
  private static List<Object> asList(Object o) {
    return (List<Object>) o;
  }

  @SuppressWarnings("unchecked")
  private static Map<String, Object> asMap(Object o) {
    return (Map<String, Object>) o;
  }

  private static List<Long> longs(Object o) {
    List<Long> out = new ArrayList<Long>();
    for (Object x : asList(o)) {
      out.add(((Number) x).longValue());
    }
    return out;
  }

  /** A minimal JSON reader for the fixture: objects, arrays, integers, strings, true/false/null. */
  static final class Json {
    private final String s;
    private int i;

    Json(String s) {
      this.s = s;
    }

    Object value() {
      ws();
      char c = s.charAt(i);
      if (c == '{') {
        return object();
      } else if (c == '[') {
        return array();
      } else if (c == '"') {
        return string();
      } else if (s.startsWith("true", i)) {
        i += 4;
        return Boolean.TRUE;
      } else if (s.startsWith("false", i)) {
        i += 5;
        return Boolean.FALSE;
      } else if (s.startsWith("null", i)) {
        i += 4;
        return null;
      }
      return number();
    }

    private Map<String, Object> object() {
      Map<String, Object> m = new LinkedHashMap<String, Object>();
      i++;
      ws();
      if (s.charAt(i) == '}') {
        i++;
        return m;
      }
      while (true) {
        ws();
        String k = string();
        ws();
        expect(':');
        m.put(k, value());
        ws();
        if (s.charAt(i) == ',') {
          i++;
        } else {
          expect('}');
          return m;
        }
      }
    }

    private List<Object> array() {
      List<Object> l = new ArrayList<Object>();
      i++;
      ws();
      if (s.charAt(i) == ']') {
        i++;
        return l;
      }
      while (true) {
        l.add(value());
        ws();
        if (s.charAt(i) == ',') {
          i++;
        } else {
          expect(']');
          return l;
        }
      }
    }

    // fixture strings are plain ASCII words ("ordered", key names): escapes are not needed
    private String string() {
      expect('"');
      int start = i;
      while (s.charAt(i) != '"') {
        if (s.charAt(i) == '\\') {
          throw new IllegalArgumentException("escaped string at " + i);
        }
        i++;
      }
      return s.substring(start, i++);
    }

    private Long number() {
      int start = i;
      if (s.charAt(i) == '-') {
        i++;
      }
      while (i < s.length() && Character.isDigit(s.charAt(i))) {
        i++;
      }
      return Long.parseLong(s.substring(start, i));
    }

    private void ws() {
      while (i < s.length() && Character.isWhitespace(s.charAt(i))) {
        i++;
      }
    }

    private void expect(char c) {
      if (s.charAt(i) != c) {
        throw new IllegalArgumentException("expected " + c + " at " + i);
      }
      i++;
    }
  }
}
