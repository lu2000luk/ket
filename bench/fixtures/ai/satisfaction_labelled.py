# Deterministic generator of bench/fixtures/ai/satisfaction_labelled.json (04 §13.4 fixtures, #81).
import json, random, sys
r = random.Random(81)
P = {  # P(signal | satisfied), P(signal | dissatisfied)
  "copy": (0.40, 0.08), "share": (0.10, 0.01), "dwell": (0.60, 0.30), "gratitude": (0.35, 0.03),
  "regenerate": (0.03, 0.35), "edit": (0.05, 0.22), "stop": (0.03, 0.18), "abandon": (0.10, 0.25),
  "rephrase": (0.05, 0.30), "negativity": (0.05, 0.45), "finish_length": (0.03, 0.12),
  "finish_filter": (0.005, 0.05), "slow": (0.05, 0.10), "srv_regenerate": (0.02, 0.15),
}
out = []
for i in range(2400):
    sat = r.random() < 0.7
    k = 0 if sat else 1
    has = {s: r.random() < p[k] for s, p in P.items()}
    out_tokens = r.randint(40, 900)
    server = {"status": "client_aborted" if has["stop"] and r.random() < 0.5 else "ok",
              "finish_reason": "content_filter" if has["finish_filter"] else ("length" if has["finish_length"] else "stop"),
              "out_tokens": out_tokens, "slow": 1 if has["slow"] else 0}
    follow = None
    if r.random() < 0.65:
        if has["srv_regenerate"]:
            follow = {"followed": 1, "srv_regenerate": 1, "gap_ms": r.randint(2000, 15000)}
        else:
            follow = {"followed": 1, "gap_ms": r.randint(3000, 300000),
                      "similarity": round(r.uniform(0.6, 0.95), 3) if has["rephrase"] else round(r.uniform(0.0, 0.4), 3),
                      "negativity": 1 if has["negativity"] else 0, "gratitude": 1 if has["gratitude"] else 0}
    sig = []
    for s in ["copy", "share", "regenerate", "edit", "stop", "abandon"]:
        if has[s]: sig.append({"signal": s})
    reading = max(out_tokens * 200, 3000)
    if r.random() < 0.8:
        sig.append({"signal": "dwell", "ms": int(reading * (r.uniform(0.6, 2.0) if has["dwell"] else r.uniform(0.05, 0.45)))})
    # the label: noisy (6 % flipped), as thumbs, a 1..5 rating or a sentiment value
    lab = sat if r.random() > 0.06 else not sat
    kind = r.random()
    if kind < 0.6: sig.append({"signal": "thumbs", "value": "up" if lab else "down"})
    elif kind < 0.9: sig.append({"signal": "rating", "value": r.choice([4, 5]) if lab else r.choice([1, 2])})
    else: sig.append({"signal": "sentiment", "value": "positive" if lab else "negative"})
    out.append({"id": "m%04d" % i, "days_ago": r.randint(0, 89), "server": server, "followup": follow, "signals": sig})
with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write('{"generator": "satisfaction_labelled (seed 81): latent satisfied 70 %, signal rates per class, 6 % label noise",\n "messages": [\n')
    f.write(",\n".join("  " + json.dumps(m, separators=(",", ":")) for m in out))
    f.write("\n ]}\n")
