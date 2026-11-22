"""Golden fixtures for Ket.Experiments.Stats (05 §8.4), generated ONCE with GrowthBook's gbstats (MIT).

Run with gbstats==0.8.0 (numpy 1.26.4, pandas 1.5.3, scipy 1.13.1; Python 3.9):

    python -m venv gbvenv && gbvenv/Scripts/python -m pip install gbstats==0.8.0
    gbvenv/Scripts/python -I server/test/fixtures/experiments/gen_gbstats.py server/test/fixtures/experiments/gbstats_golden.json

Output: {"generator", "gbstats", "analyses": [200 fixtures through gbstats.process_experiment_results],
"one_sided": [gbstats one-sided t-tests], "srm": [gbstats.utils.check_srm], "dist": [scipy distribution values],
"adjust": [Holm / Benjamini-Hochberg reference], "power": [two-sample z power / MDE reference]}.

Every fixture's input is in Ket's sufficient-statistics names (per variant `n, sum_y, sum_y2, sum_x, sum_x2, sum_xy`
plus `q_n, q_nstar, q, q_lower, q_upper` for quantiles); `to_row` maps them to gbstats' query columns. The
`adjust` and `power` sections are not in gbstats 0.8.0 (GrowthBook does them in its TypeScript back end): they are
plain reference implementations of the textbook formulas, kept here so the Elixir side is checked against an
independent computation. Infinities are written as the strings "inf" / "-inf".
"""

import json
import math
import sys
from dataclasses import asdict

import numpy as np
from scipy.stats import chi2, norm, t

import gbstats
from gbstats.frequentist.tests import (
    FrequentistConfig,
    OneSidedTreatmentGreaterTTest,
    OneSidedTreatmentLesserTTest,
)
from gbstats.gbstats import process_experiment_results
from gbstats.models.statistics import ProportionStatistic, SampleMeanStatistic, RegressionAdjustedStatistic
from gbstats.utils import check_srm

rng = np.random.default_rng(20261122)


def f(x):
    if x is None:
        return None
    x = float(x)
    if math.isinf(x):
        return "inf" if x > 0 else "-inf"
    if math.isnan(x):
        raise ValueError("NaN in a fixture")
    return x


# ---- per-variant sufficient statistics from simulated units ----


def arm(metric, n, effect, base):
    """One arm's sufficient statistics: `base` holds the shared parameters, `effect` the relative lift."""
    kind = metric["type"]
    out = {"n": int(n)}
    if n == 0:
        return {**out, "sum_y": 0.0, "sum_y2": 0.0, "sum_x": 0.0, "sum_x2": 0.0, "sum_xy": 0.0}
    if kind == "binomial":
        p = min(0.98, base["p"] * (1 + effect))
        if metric.get("cuped"):
            x = (rng.random(n) < base["px"]).astype(float)
            # converters before are likelier to convert after
            py = np.where(x > 0, np.minimum(1, p * base["rho"] + p), p * (1 - base["px"] * base["rho"]))
            y = (rng.random(n) < np.clip(py, 0, 1)).astype(float)
        else:
            y = (rng.random(n) < p).astype(float)
            x = np.zeros(n)
    elif kind == "mean":
        if metric.get("cuped"):
            x = rng.gamma(base["shape"], base["scale"], n)
            noise = rng.normal(0, base["noise"], n)
            y = np.maximum(0, base["beta"] * x + noise + base["mu"]) * (1 + effect)
        else:
            if base["dist"] == "poisson":
                y = rng.poisson(base["mu"] * (1 + effect), n).astype(float)
            elif base["dist"] == "lognormal":
                y = rng.lognormal(math.log(base["mu"] * (1 + effect)), base["sigma"], n)
            else:
                y = rng.normal(base["mu"] * (1 + effect), base["sigma"], n)
            x = np.zeros(n)
    elif kind == "ratio":
        if metric["denominator_type"] == "binomial":
            x = (rng.random(n) < base["px"]).astype(float)
        else:
            x = rng.poisson(base["lam"], n).astype(float) + 1
        if metric["main_type"] == "binomial":
            y = ((rng.random(n) < min(0.95, base["p"] * (1 + effect))) & (x > 0)).astype(float)
        else:
            y = rng.poisson(base["r"] * (1 + effect) * x).astype(float)
    elif kind == "quantile_unit":
        y = rng.lognormal(math.log(base["mu"] * (1 + effect)), base["sigma"], n)
        nu = metric["quantile"]
        half = 1.959963984540054 * math.sqrt(nu * (1 - nu) / n)
        return {
            **out,
            "sum_y": float(y.sum()),
            "sum_y2": float((y * y).sum()),
            "sum_x": 0.0,
            "sum_x2": 0.0,
            "sum_xy": 0.0,
            "q_n": int(n),
            "q_nstar": int(n),
            "q": float(np.quantile(y, nu)),
            "q_lower": float(np.quantile(y, max(0.0, nu - half))),
            "q_upper": float(np.quantile(y, min(1.0, nu + half))),
        }
    elif kind == "quantile_event":
        k = rng.poisson(base["events"], n) + 1
        vals = rng.lognormal(math.log(base["mu"] * (1 + effect)), base["sigma"], int(k.sum()))
        nu = metric["quantile"]
        m = len(vals)
        q = float(np.quantile(vals, nu))
        half = 1.959963984540054 * math.sqrt(nu * (1 - nu) / m)
        owner = np.repeat(np.arange(n), k)
        s = np.bincount(owner, weights=(vals <= q).astype(float), minlength=n)
        kk = k.astype(float)
        return {
            **out,
            "sum_y": float(s.sum()),
            "sum_y2": float((s * s).sum()),
            "sum_x": float(kk.sum()),
            "sum_x2": float((kk * kk).sum()),
            "sum_xy": float((s * kk).sum()),
            "q_n": int(m),
            "q_nstar": int(m),
            "q": q,
            "q_lower": float(np.quantile(vals, max(0.0, nu - half))),
            "q_upper": float(np.quantile(vals, min(1.0, nu + half))),
        }
    else:
        raise ValueError(kind)
    return {
        **out,
        "sum_y": float(y.sum()),
        "sum_y2": float((y * y).sum()),
        "sum_x": float(x.sum()),
        "sum_x2": float((x * x).sum()),
        "sum_xy": float((x * y).sum()),
    }


def to_row(metric, v, name):
    kind = metric["type"]
    row = {"dimension": "All", "variation": name, "users": v["n"], "count": v["n"]}
    row["main_sum"] = v["sum_y"]
    row["main_sum_squares"] = v["sum_y2"]
    if kind == "ratio" or kind == "quantile_event":
        row["denominator_sum"] = v["sum_x"]
        row["denominator_sum_squares"] = v["sum_x2"]
        row["main_denominator_sum_product"] = v["sum_xy"]
    if metric.get("cuped"):
        row["covariate_sum"] = v["sum_x"]
        row["covariate_sum_squares"] = v["sum_x2"]
        row["main_covariate_sum_product"] = v["sum_xy"]
    if kind.startswith("quantile"):
        for a, b in [("q_n", "quantile_n"), ("q_nstar", "quantile_nstar"), ("q", "quantile"),
                     ("q_lower", "quantile_lower"), ("q_upper", "quantile_upper")]:
            row[b] = v[a]
    return row


def gb_metric(metric):
    kind = metric["type"]
    if kind == "ratio":
        st, main, den = "ratio", metric["main_type"], metric["denominator_type"]
    elif kind.startswith("quantile"):
        st, main, den = kind, "quantile", None
    else:
        st, main, den = ("mean_ra" if metric.get("cuped") else "mean"), ("binomial" if kind == "binomial" else "count"), None
    prior = metric.get("prior") or {}
    return {
        "id": "m",
        "name": "m",
        "statistic_type": st,
        "main_metric_type": main,
        "denominator_metric_type": den,
        "covariate_metric_type": main if metric.get("cuped") else None,
        "inverse": bool(metric.get("inverse")),
        "prior_proper": bool(prior.get("proper")),
        "prior_mean": prior.get("mean", 0),
        "prior_stddev": prior.get("stddev", 0.1),
        "quantile_value": metric.get("quantile"),
    }


def run_gbstats(metric, analysis, variants):
    names = [v["variant"] for v in variants]
    data = {
        "metrics": {"m": gb_metric(metric)},
        "analyses": [{
            "var_names": names,
            "var_ids": names,
            "weights": analysis["weights"],
            "baseline_index": 0,
            "dimension": "",
            "stats_engine": analysis["engine"],
            "sequential_testing_enabled": analysis["sequential"],
            "sequential_tuning_parameter": analysis["n_star"],
            "difference_type": analysis["difference_type"],
            "phase_length_days": analysis["phase_length_days"],
            "alpha": analysis["alpha"],
            "max_dimensions": 20,
        }],
        "query_results": [{"rows": [to_row(metric, v, v["variant"]) for v in variants], "metrics": ["m"]}],
    }
    res = process_experiment_results(data)
    dim = res[0]["analyses"][0]["dimensions"][0]
    out_vs = []
    for i, gv in enumerate(dim["variations"]):
        o = {"variant": names[i], "mean": f(gv["stats"]["mean"]), "stddev": f(gv["stats"]["stddev"]),
             "users": gv["users"]}
        if i > 0:
            o["expected"] = f(gv["expected"])
            o["ci"] = [f(c) for c in gv["ci"]]
            o["uplift_mean"] = f(gv["uplift"]["mean"])
            o["uplift_stddev"] = f(gv["uplift"]["stddev"])
            o["error"] = gv["errorMessage"]
            if "pValue" in gv:
                o["p_value"] = f(gv["pValue"])
            else:
                o["chance_to_win"] = f(gv["chanceToWin"])
                o["risk"] = [f(r) for r in gv["risk"]]
        out_vs.append(o)
    return {"srm": f(dim["srm"]), "variants": out_vs}


# ---- the 200 analysis fixtures ----


def base_for(metric):
    kind = metric["type"]
    if kind == "binomial":
        return {"p": float(rng.uniform(0.02, 0.6)), "px": float(rng.uniform(0.05, 0.5)),
                "rho": float(rng.uniform(0.1, 0.9))}
    if kind == "mean":
        return {"dist": str(rng.choice(["poisson", "lognormal", "normal"])), "mu": float(rng.uniform(0.5, 50)),
                "sigma": float(rng.uniform(0.2, 1.5)), "shape": float(rng.uniform(0.5, 4)),
                "scale": float(rng.uniform(0.5, 10)), "beta": float(rng.uniform(0.2, 1.5)),
                "noise": float(rng.uniform(0.5, 8))}
    if kind == "ratio":
        return {"px": float(rng.uniform(0.2, 0.9)), "lam": float(rng.uniform(0.5, 6)),
                "p": float(rng.uniform(0.05, 0.5)), "r": float(rng.uniform(0.05, 3))}
    return {"mu": float(rng.uniform(1, 100)), "sigma": float(rng.uniform(0.2, 1.2)),
            "events": float(rng.uniform(1, 6))}


def fixture(i, metric, analysis, arms=2, n_range=(200, 20000), lift_sd=0.08, skew=None, special=None):
    weights = analysis.get("weights")
    if weights is None:
        w = [1.0 / arms] * arms
        if rng.random() < 0.25:
            raw = rng.uniform(0.2, 1.0, arms)
            w = list(raw / raw.sum())
        weights = [float(x) for x in w]
    analysis = {"engine": "frequentist", "sequential": False, "n_star": 5000, "alpha": 0.05,
                "difference_type": "relative", "phase_length_days": 1, **analysis, "weights": weights}
    base = base_for(metric)
    total = int(rng.integers(n_range[0], n_range[1]))
    variants = []
    for a in range(arms):
        share = weights[a]
        n = int(rng.binomial(total, share)) if skew is None else int(total * share * (skew if a == 1 else 1))
        lift = 0.0 if a == 0 else float(rng.normal(0, lift_sd))
        v = arm(metric, max(n, 2), lift, base)
        variants.append({"variant": "control" if a == 0 else f"t{a}", **v})
    if special:
        special(variants)
    expected = run_gbstats(metric, analysis, variants)
    return {"id": f"a{i:03d}", "metric": metric, "analysis": analysis, "variants": variants, "expected": expected}


def zero_control(vs):
    vs[0].update({"sum_y": 0.0, "sum_y2": 0.0, "sum_xy": 0.0})


def constant_arm(vs):
    n = vs[1]["n"]
    vs[1].update({"sum_y": float(n), "sum_y2": float(n), "sum_x": 0.0, "sum_x2": 0.0, "sum_xy": 0.0})


def empty_treatment(vs):
    vs[1].update({"n": 0, "sum_y": 0.0, "sum_y2": 0.0, "sum_x": 0.0, "sum_x2": 0.0, "sum_xy": 0.0})


def flat_covariate(vs):
    for v in vs:
        v.update({"sum_x": 0.0, "sum_x2": 0.0, "sum_xy": 0.0})


def negative_control(vs):
    vs[0].update({"sum_y": -abs(vs[0]["sum_y"]) - 1.0})


def plans():
    p = []
    mean = {"type": "mean"}
    binom = {"type": "binomial"}
    # fixed-horizon frequentist
    for _ in range(15):
        p.append((dict(binom), {}, {}))
    for _ in range(14):
        p.append((dict(mean), {}, {}))
    for _ in range(4):
        p.append((dict(mean), {"alpha": float(rng.choice([0.01, 0.1, 0.2]))}, {}))
    # sequential
    for _ in range(14):
        p.append((dict(binom), {"sequential": True, "n_star": float(rng.choice([1000, 5000, 20000]))}, {}))
    for _ in range(14):
        p.append((dict(mean), {"sequential": True, "n_star": float(rng.choice([500, 5000, 50000]))}, {}))
    for _ in range(4):
        p.append((dict(mean), {"sequential": True, "alpha": 0.1}, {}))
    # CUPED (frequentist, sequential, Bayesian)
    for _ in range(9):
        p.append(({"type": "mean", "cuped": True}, {}, {}))
    for _ in range(6):
        p.append(({"type": "binomial", "cuped": True}, {}, {}))
    for _ in range(5):
        p.append(({"type": "mean", "cuped": True}, {"sequential": True}, {}))
    for _ in range(6):
        p.append(({"type": "mean", "cuped": True}, {"engine": "bayesian"}, {}))
    for _ in range(3):
        p.append(({"type": "binomial", "cuped": True}, {"engine": "bayesian"}, {}))
    # ratio / delta method
    for d, m in [("count", "count"), ("binomial", "count"), ("count", "binomial")]:
        for _ in range(6):
            p.append(({"type": "ratio", "denominator_type": d, "main_type": m}, {}, {}))
    for _ in range(4):
        p.append(({"type": "ratio", "denominator_type": "count", "main_type": "count"}, {"sequential": True}, {}))
    for _ in range(6):
        p.append(({"type": "ratio", "denominator_type": "count", "main_type": "count"}, {"engine": "bayesian"}, {}))
    # Bayesian
    for _ in range(8):
        p.append((dict(binom), {"engine": "bayesian"}, {}))
    for _ in range(6):
        p.append((dict(mean), {"engine": "bayesian"}, {}))
    for _ in range(8):
        sd = float(rng.choice([0.05, 0.1, 0.3, 1.0]))
        mu = float(rng.choice([0.0, 0.0, 0.02, -0.05]))
        m = dict([binom, mean][int(rng.integers(0, 2))])
        m["prior"] = {"proper": True, "mean": mu, "stddev": sd}
        p.append((m, {"engine": "bayesian"}, {}))
    for _ in range(4):
        p.append(({"type": "binomial", "inverse": True}, {"engine": "bayesian"}, {}))
    for _ in range(2):
        p.append(({"type": "mean", "inverse": True, "prior": {"proper": True, "mean": 0, "stddev": 0.3}},
                  {"engine": "bayesian"}, {}))
    # quantiles
    for _ in range(5):
        p.append(({"type": "quantile_unit", "quantile": float(rng.choice([0.5, 0.9, 0.95, 0.99]))}, {}, {}))
    for _ in range(3):
        p.append(({"type": "quantile_unit", "quantile": 0.9}, {"engine": "bayesian"}, {}))
    for _ in range(4):
        p.append(({"type": "quantile_event", "quantile": float(rng.choice([0.5, 0.9]))}, {}, {"n_range": (200, 3000)}))
    # absolute / scaled differences
    for _ in range(4):
        p.append((dict(mean), {"difference_type": "absolute"}, {}))
    for _ in range(3):
        p.append((dict(binom), {"difference_type": "absolute", "sequential": True}, {}))
    for _ in range(3):
        p.append((dict(mean), {"difference_type": "absolute", "engine": "bayesian"}, {}))
    for _ in range(3):
        p.append((dict(binom), {"difference_type": "scaled", "phase_length_days": float(rng.choice([1, 7, 14.5]))}, {}))
    for _ in range(2):
        p.append((dict(mean), {"difference_type": "scaled", "engine": "bayesian",
                               "phase_length_days": 3}, {}))
    # multi-arm
    for arms in [3, 3, 4, 4, 5]:
        p.append((dict(binom), {}, {"arms": arms}))
    for arms in [3, 4]:
        p.append((dict(mean), {"sequential": True}, {"arms": arms}))
    for arms in [3, 4]:
        p.append((dict(binom), {"engine": "bayesian"}, {"arms": arms}))
    p.append(({"type": "mean", "cuped": True}, {}, {"arms": 3}))
    # SRM: skewed split
    p.append((dict(binom), {}, {"skew": 1.15}))
    p.append((dict(mean), {"engine": "bayesian"}, {"skew": 0.9}))
    # small samples and edge cases
    p.append((dict(binom), {}, {"n_range": (20, 60)}))
    p.append((dict(mean), {"sequential": True}, {"n_range": (10, 40)}))
    p.append((dict(binom), {}, {"special": zero_control}))
    p.append((dict(binom), {"engine": "bayesian"}, {"special": zero_control}))
    p.append((dict(mean), {}, {"special": constant_arm}))
    p.append((dict(mean), {"engine": "bayesian"}, {"special": empty_treatment}))
    p.append(({"type": "mean", "cuped": True}, {}, {"special": flat_covariate}))
    p.append(({"type": "mean", "cuped": True}, {"engine": "bayesian"}, {"special": flat_covariate}))
    p.append(({"type": "mean"}, {"difference_type": "absolute"}, {"special": negative_control}))
    p.append((dict(binom), {}, {"n_range": (500000, 2000000), "lift_sd": 0.01}))
    p.append((dict(mean), {"sequential": True}, {"n_range": (200000, 600000), "lift_sd": 0.02}))
    return p


def analyses():
    out = []
    for i, (metric, analysis, kw) in enumerate(plans()):
        metric = {k: (v.item() if hasattr(v, "item") else v) for k, v in metric.items()}
        out.append(fixture(i, metric, analysis, **kw))
    return out


# ---- other sections ----


def one_sided():
    out = []
    for i in range(24):
        n_a, n_b = int(rng.integers(100, 20000)), int(rng.integers(100, 20000))
        binom = i % 2 == 0
        if binom:
            p = float(rng.uniform(0.05, 0.5))
            sa = ProportionStatistic(n=n_a, sum=float(rng.binomial(n_a, p)))
            sb = ProportionStatistic(n=n_b, sum=float(rng.binomial(n_b, p * (1 + rng.normal(0, 0.1)))))
            a = {"n": n_a, "sum_y": sa.sum, "sum_y2": sa.sum}
            b = {"n": n_b, "sum_y": sb.sum, "sum_y2": sb.sum}
        else:
            ya = rng.lognormal(1, 0.8, n_a)
            yb = rng.lognormal(1 + rng.normal(0, 0.05), 0.8, n_b)
            sa = SampleMeanStatistic(n=n_a, sum=float(ya.sum()), sum_squares=float((ya * ya).sum()))
            sb = SampleMeanStatistic(n=n_b, sum=float(yb.sum()), sum_squares=float((yb * yb).sum()))
            a = {"n": n_a, "sum_y": sa.sum, "sum_y2": sa.sum_squares}
            b = {"n": n_b, "sum_y": sb.sum, "sum_y2": sb.sum_squares}
        side = "greater" if i % 4 < 2 else "lesser"
        alpha = float(rng.choice([0.05, 0.1]))
        diff = "relative" if i % 3 else "absolute"
        cls = OneSidedTreatmentGreaterTTest if side == "greater" else OneSidedTreatmentLesserTTest
        r = cls(sa, sb, FrequentistConfig(alpha=alpha, difference_type=diff)).compute_result()
        out.append({"id": f"o{i:02d}", "type": "binomial" if binom else "mean", "side": side, "alpha": alpha,
                    "difference_type": diff, "control": a, "treatment": b,
                    "expected": {"expected": f(r.expected), "ci": [f(c) for c in r.ci], "p_value": f(r.p_value)}})
    return out


def srm():
    out = []
    for i in range(20):
        k = int(rng.integers(2, 6))
        w = [float(x) for x in rng.uniform(0.1, 1, k)]
        if i == 3:
            w[1] = 0.0
        total = int(rng.integers(0 if i == 5 else 100, 200000))
        users = [int(x) for x in rng.multinomial(total, np.array(w) / sum(w))] if total else [0] * k
        if i % 4 == 1:
            users[0] = int(users[0] * 1.05)
        out.append({"users": users, "weights": w, "p": f(check_srm(users, w))})
    return out


def dist():
    out = []
    for x in [-8.5, -3.2, -1.96, -0.5, 0.0, 0.3, 1.0, 2.5, 6.0]:
        out.append({"fn": "norm_cdf", "x": x, "v": f(norm.cdf(x))})
    for p in [1e-10, 1e-6, 0.001, 0.025, 0.05, 0.3, 0.5, 0.8, 0.95, 0.975, 0.999, 1 - 1e-9]:
        out.append({"fn": "norm_ppf", "p": p, "v": f(norm.ppf(p))})
    for df in [1.0, 2.5, 7.0, 30.0, 151.3, 2048.0, 49999.5, 1.0e6]:
        for x in [-4.0, -1.5, 0.2, 2.1, 5.5]:
            out.append({"fn": "t_cdf", "x": x, "df": df, "v": f(t.cdf(x, df))})
        for p in [0.9, 0.95, 0.975, 0.995]:
            out.append({"fn": "t_ppf", "p": p, "df": df, "v": f(t.ppf(p, df))})
    for k in [1, 2, 3, 4, 7, 19]:
        for x in [0.01, 0.8, 3.0, 9.5, 31.0, 80.0]:
            out.append({"fn": "chi2_sf", "x": x, "df": k, "v": f(chi2.sf(x, k))})
    return out


def holm(ps):
    m = len(ps)
    order = sorted(range(m), key=lambda i: ps[i])
    adj = [0.0] * m
    running = 0.0
    for rank, i in enumerate(order):
        running = max(running, min(1.0, (m - rank) * ps[i]))
        adj[i] = running
    return adj


def bh(ps):
    m = len(ps)
    order = sorted(range(m), key=lambda i: ps[i], reverse=True)
    adj = [0.0] * m
    running = 1.0
    for k, i in enumerate(order):
        rank = m - k
        running = min(running, min(1.0, ps[i] * m / rank))
        adj[i] = running
    return adj


def adjust():
    out = []
    for i in range(12):
        m = int(rng.integers(1, 9))
        ps = [float(x) for x in rng.uniform(0, 0.2, m) ** (1 + i % 3)]
        if i == 4:
            ps = [0.01, 0.01, 0.04, 0.04]
        out.append({"p": ps, "holm": holm(ps), "bh": bh(ps)})
    return out


def power():
    out = []
    for i in range(16):
        alpha = float(rng.choice([0.01, 0.05, 0.1]))
        pw = float(rng.choice([0.8, 0.9]))
        mean = float(rng.uniform(0.02, 40))
        sd = float(math.sqrt(mean * (1 - mean)) if mean < 1 else rng.uniform(0.5, 3) * mean)
        rel = float(rng.uniform(0.01, 0.2))
        arms = int(rng.choice([2, 2, 3, 4]))
        a = alpha / (arms - 1)
        za, zb = norm.ppf(1 - a / 2), norm.ppf(pw)
        delta = rel * mean
        n = 2 * (za + zb) ** 2 * sd * sd / (delta * delta)
        n_given = int(rng.integers(500, 50000))
        mde_abs = (za + zb) * math.sqrt(2 * sd * sd / n_given)
        se = math.sqrt(2 * sd * sd / n_given)
        achieved = norm.cdf(delta / se - za) + norm.cdf(-delta / se - za)
        out.append({"alpha": alpha, "power": pw, "mean": mean, "sd": sd, "mde": rel, "arms": arms,
                    "n_per_arm": f(n), "n_given": n_given, "mde_given": f(mde_abs / mean),
                    "power_given": f(achieved)})
    return out


def main(path):
    data = {
        "generator": "server/test/fixtures/experiments/gen_gbstats.py",
        "gbstats": gbstats.__version__ if hasattr(gbstats, "__version__") else "0.8.0",
        "analyses": analyses(),
        "one_sided": one_sided(),
        "srm": srm(),
        "dist": dist(),
        "adjust": adjust(),
        "power": power(),
    }
    assert len(data["analyses"]) == 200, len(data["analyses"])
    with open(path, "w", newline="\n") as fh:
        json.dump(data, fh, indent=1, sort_keys=True, allow_nan=False)
        fh.write("\n")


if __name__ == "__main__":
    main(sys.argv[1])
