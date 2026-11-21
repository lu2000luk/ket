package flags_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"ket.dev/go/flags"
)

// packages/flag-vectors, read in place.
func vectors(t *testing.T, name string) map[string]any {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "flag-vectors", name))
	if err != nil {
		t.Fatal(err)
	}
	v, err := flags.Decode(raw)
	if err != nil {
		t.Fatal(err)
	}
	return v.(map[string]any)
}

func list(v any) []any { l, _ := v.([]any); return l }

func obj(v any) map[string]any { m, _ := v.(map[string]any); return m }

func TestHashVectors(t *testing.T) {
	v := vectors(t, "hash.json")
	n := 0
	for _, x := range list(v["murmur3"]) {
		c := obj(x)
		if got := flags.Murmur3([]byte(c["input"].(string))); float64(got) != c["h"] {
			t.Errorf("murmur3(%q) = %d, want %v", c["input"], got, c["h"])
		}
		n++
	}
	for _, x := range list(v["bucket"]) {
		c := obj(x)
		if got := flags.Bucket(c["salt"].(string), c["purpose"].(string), c["unit"].(string)); float64(got) != c["bucket"] {
			t.Errorf("bucket(%v) = %d, want %v", c["input"], got, c["bucket"])
		}
		n++
	}
	t.Logf("%d hash vectors", n)
}

func TestKexVectors(t *testing.T) {
	v := vectors(t, "kex.json")
	now := int64(v["now"].(float64))
	ctxs := obj(v["contexts"])
	cases := list(v["cases"])
	for _, x := range cases {
		c := obj(x)
		name, _ := c["name"].(string)
		l, err := flags.Load(obj(c["payload"]))
		if err != nil {
			t.Errorf("%s: load: %v", name, err)
			continue
		}
		unit, _ := c["unit"].(string)
		var got any = "error"
		if flags.Validate(c["kir"], l) == nil {
			if b, err := flags.EvalCondition(c["kir"], ctxs[c["context"].(string)], l, flags.EvalOptions{Now: now, Unit: unit}); err == nil {
				got = b
			}
		}
		if got != c["expect"] {
			t.Errorf("%s: got %v, want %v", name, got, c["expect"])
		}
	}
	rejects := list(v["rejects"])
	for _, x := range rejects {
		c := obj(x)
		l, err := flags.Load(obj(c["payload"]))
		if err == nil && flags.Validate(c["kir"], l) == nil {
			t.Errorf("%s: accepted", c["name"])
		}
	}
	t.Logf("%d kex cases, %d rejects (%d server cases skipped)", len(cases), len(rejects), len(list(v["serverCases"])))
}

func jsonEq(t *testing.T, a, b any) bool {
	x, err1 := json.Marshal(a)
	y, err2 := json.Marshal(b)
	if err1 != nil || err2 != nil {
		t.Fatal(err1, err2)
	}
	return string(x) == string(y)
}

func TestFlagVectors(t *testing.T) {
	v := vectors(t, "flags.json")
	now := int64(v["now"].(float64))
	ctxs := obj(v["contexts"])
	sets := map[string]*flags.Ruleset{}
	cases := list(v["cases"])
	for _, x := range cases {
		c := obj(x)
		name := c["name"].(string)
		pk := c["payload"].(string)
		rs := sets[pk]
		if rs == nil {
			var err error
			if rs, err = flags.LoadRuleset(obj(obj(v["payloads"])[pk])); err != nil {
				t.Fatal(err)
			}
			sets[pk] = rs
		}
		typ, _ := c["type"].(string)
		r := rs.Evaluate(c["flag"].(string), obj(ctxs[c["context"].(string)]), flags.Options{Default: c["default"], Type: typ, Now: now})
		want := obj(c["expect"])
		got := map[string]any{
			"value": r.Value, "variant": r.Variant, "reason": r.Reason, "reasonDetail": r.ReasonDetail,
			"ruleId": r.RuleID, "errorCode": r.ErrorCode, "experimentId": r.ExperimentID,
			"flagVersion": float64(r.FlagVersion), "flagId": r.FlagID, "unit": r.Unit, "track": r.Track,
		}
		for _, k := range []string{"value", "variant", "reason", "reasonDetail", "ruleId", "errorCode", "experimentId"} {
			w, listed := want[k]
			if !listed && k != "value" {
				w = "" // absent: the empty string in Result
			}
			if !jsonEq(t, got[k], w) {
				t.Errorf("%s: %s = %#v, want %#v", name, k, got[k], w)
			}
		}
		for _, k := range []string{"flagVersion", "flagId", "unit", "track"} {
			if w, listed := want[k]; listed && !jsonEq(t, got[k], w) {
				t.Errorf("%s: %s = %#v, want %#v", name, k, got[k], w)
			}
		}
		// values compare strictly: an integer accessor returns an integer
		if typ == flags.TypeInteger && r.ErrorCode == "" {
			if _, ok := r.Value.(int64); !ok {
				t.Errorf("%s: integer accessor returned %T", name, r.Value)
			}
		}
	}
	t.Logf("%d flag cases (%d server cases skipped)", len(cases), len(list(v["serverCases"])))
}

func TestSemver(t *testing.T) {
	order := []string{"1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0", "2.0.0", "10.0.0"}
	for i := 1; i < len(order); i++ {
		a, _ := flags.ParseSemver(order[i-1])
		b, _ := flags.ParseSemver(order[i])
		if flags.CompareSemver(a, b) >= 0 {
			t.Errorf("%s !< %s", order[i-1], order[i])
		}
	}
	for _, bad := range []string{"v1.0.0", "1.0", "01.0.0", "1.0.0-01", "1.0.0+", "1.0.0-"} {
		if _, ok := flags.ParseSemver(bad); ok {
			t.Errorf("%s parsed", bad)
		}
	}
}
