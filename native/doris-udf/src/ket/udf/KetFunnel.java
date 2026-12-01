// SPDX-License-Identifier: AGPL-3.0-only
package ket.udf;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.util.ArrayList;
import java.util.Arrays;

/**
 * The ket_funnel Java UDAF (docs/plan/11-analytics-backends-and-install.md section 7.6): the ordered/strict funnel
 * fold of Ket.Query.Funnels on Doris, which has no arrayFold. Per user it collects (ts_ms, mask) rows, sorts them
 * by (ts, mask) as the ClickHouse SQL does, runs the same greedy state machine and returns the furthest attempt's
 * step timestamps (empty when the user never did step 0), so level = the array's length.
 *
 * <p>Registered by Ket.Analytics.Doris.Migrator as
 * {@code ket_funnel(BIGINT ts_ms, BIGINT mask, BIGINT window_ms, TINYINT mode, STRING masks) RETURNS ARRAY<BIGINT>}:
 * bit k (k &lt; n) of mask is step k, bit n + j exclusion j; mode 0 is ordered, 1 strict; masks holds the exclusion
 * bits that break a live attempt at each level 1..n, comma-separated (so n = the number of entries). window_ms,
 * mode and masks are the same on every row of a call.
 *
 * <p>The rule (the Elixir oracle Ket.Query.Funnels.Oracle is the reference): per level i the state holds the live
 * attempt that reached it and the last attempt that ever did. Level 1: a step-0 event starts a new attempt (the
 * latest start wins). Level i &gt; 1: a step i-1 event extends level i-1's live attempt when that attempt started
 * at most window_ms before (inclusive). Otherwise a level keeps its live attempt, except in strict order (any
 * other event breaks it) and when the event carries an exclusion that spans the level.
 */
public class KetFunnel {

  /** One user's rows. */
  public static class State {
    long[] ts = new long[16];
    long[] mask = new long[16];
    int size;
    long window;
    int mode;
    long[] levels;

    void push(long t, long m) {
      if (size == ts.length) {
        ts = Arrays.copyOf(ts, size * 2);
        mask = Arrays.copyOf(mask, size * 2);
      }
      ts[size] = t;
      mask[size] = m;
      size++;
    }

    void options(long window, int mode, long[] levels) {
      if (this.levels == null) {
        this.window = window;
        this.mode = mode;
        this.levels = levels;
      }
    }
  }

  public State create() {
    return new State();
  }

  public void destroy(State state) {}

  public void reset(State state) {
    state.size = 0;
    state.levels = null;
  }

  public void add(State state, Long ts, Long mask, Long window, Byte mode, String masks) {
    if (ts == null || mask == null || masks == null) {
      return;
    }
    if (state.levels == null) {
      state.options(window == null ? 0 : window, mode == null ? 0 : mode, parseMasks(masks));
    }
    state.push(ts, mask);
  }

  public void merge(State state, State other) {
    if (other.levels == null) {
      return;
    }
    state.options(other.window, other.mode, other.levels);
    for (int i = 0; i < other.size; i++) {
      state.push(other.ts[i], other.mask[i]);
    }
  }

  public void serialize(State state, DataOutputStream out) throws IOException {
    int n = state.levels == null ? -1 : state.levels.length;
    out.writeInt(n);
    if (n < 0) {
      return;
    }
    out.writeLong(state.window);
    out.writeInt(state.mode);
    for (long l : state.levels) {
      out.writeLong(l);
    }
    out.writeInt(state.size);
    for (int i = 0; i < state.size; i++) {
      out.writeLong(state.ts[i]);
      out.writeLong(state.mask[i]);
    }
  }

  public void deserialize(State state, DataInputStream in) throws IOException {
    reset(state);
    int n = in.readInt();
    if (n < 0) {
      return;
    }
    long window = in.readLong();
    int mode = in.readInt();
    long[] levels = new long[n];
    for (int i = 0; i < n; i++) {
      levels[i] = in.readLong();
    }
    state.options(window, mode, levels);
    int size = in.readInt();
    for (int i = 0; i < size; i++) {
      state.push(in.readLong(), in.readLong());
    }
  }

  public ArrayList<Long> getValue(State state) {
    ArrayList<Long> out = new ArrayList<Long>();
    if (state.levels == null) {
      return out;
    }
    for (long t : fold(state.ts, state.mask, state.size, state.levels, state.window, state.mode == 1)) {
      out.add(t);
    }
    return out;
  }

  /** The per-level exclusion masks of the masks argument. */
  static long[] parseMasks(String masks) {
    String[] parts = masks.split(",");
    long[] out = new long[parts.length];
    for (int i = 0; i < parts.length; i++) {
      out[i] = Long.parseLong(parts[i].trim());
    }
    return out;
  }

  /**
   * The fold over the first {@code size} rows of ts and mask (any order) for {@code levels.length} steps: the
   * step timestamps of the furthest attempt (empty: level 0).
   */
  public static long[] fold(long[] ts, long[] mask, int size, long[] levels, long window, boolean strict) {
    int n = levels.length;
    long[][] rows = new long[size][];
    for (int i = 0; i < size; i++) {
      rows[i] = new long[] {ts[i], mask[i]};
    }
    Arrays.sort(rows, (a, b) -> a[0] != b[0] ? Long.compare(a[0], b[0]) : Long.compare(a[1], b[1]));

    long[][] live = new long[n][];
    long[][] reached = new long[n][];
    for (long[] row : rows) {
      long t = row[0];
      long m = row[1];
      long[][] next = new long[n][];
      for (int i = 1; i <= n; i++) {
        long[] nc = advance(i, t, m, live, window);
        if (nc == null) {
          nc = keep(live[i - 1], m, strict, levels[i - 1]);
        }
        next[i - 1] = nc;
        if (nc != null) {
          reached[i - 1] = nc;
        }
      }
      live = next;
    }

    int level = 0;
    for (long[] r : reached) {
      if (r != null) {
        level++;
      }
    }
    return level == 0 ? new long[0] : reached[level - 1];
  }

  // a new live attempt for level i from this event, or null
  private static long[] advance(int i, long t, long m, long[][] live, long window) {
    if (i == 1) {
      return bit(m, 0) ? new long[] {t} : null;
    }
    long[] prev = live[i - 2];
    if (bit(m, i - 1) && prev != null && t <= prev[0] + window) {
      long[] out = Arrays.copyOf(prev, prev.length + 1);
      out[prev.length] = t;
      return out;
    }
    return null;
  }

  private static long[] keep(long[] live, long m, boolean strict, long excl) {
    if (strict || (m & excl) != 0) {
      return null;
    }
    return live;
  }

  private static boolean bit(long m, int b) {
    return ((m >>> b) & 1L) == 1L;
  }
}
