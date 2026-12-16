#!/usr/bin/env python3
"""Energy fee session (runbook §42): the energy each platform adds per request over the same function
in a plain Docker container, measured in one session at one fixed request rate.

Written with the pre-registration, before any efee_ data existed. Per platform arm (of, fn, kn, owcli,
owdrv), its platform runs from both passes are pooled and compared with the plain runs of the plain
blocks right before and right after each of its legs (runbook §42.3):

  energy per request (mJ)   e = 1000 x (RAPL J - P_idle x wall) / successes     paper Eq. 6
                            platform: P_idle from the leg's own idle probe
                            plain:    from the block's own idle probe (plain_docker.py mj_inv_probe)
  host CPU per request (ms) (host CPU-s - idle host cores x window) / successes x 1000
  energy fee                median(platform e) - median(bracketing plain e)
  CPU fee                   median(platform host ms) - median(bracketing plain host ms)
  J per CPU-second          energy fee / CPU fee  (mJ / ms)

Descriptive split of the CPU fee (runbook §42.6, added before any efee_ data; no prediction):
  cp ms                     platform control-plane CPU per request, idle-subtracted (plain has none)
  Docker fee                median(platform Docker ms) - median(plain Docker ms); Docker = dockerd,
                            docker-proxy, containerd and shims (docker/containerd.service cgroups)
  rest                      CPU fee - cp - Docker fee: kernel, function and load-generator differences
These are CPU times, measured; the energy fee is not split (one meter, §39.5).

Intervals: 95 % percentile bootstrap, 5000 resamples of runs within each group, fixed seed.

    python3 tools/efee_analysis.py [--res results] [--out results/efee_analysis]
    python3 tools/efee_analysis.py --amend 42.9     light platforms at 300 requests/s, c = 4, 15000
                                                    requests per run (runbook §42.9): prefix
                                                    efee_amend42_9_, predictions R1-R3, paper wording
"""
import argparse
import glob
import json
import os
import random
import statistics

PFX = "efee_"
RATE = 60.0          # requests/s of every measured run (run_final.sh EFEE_RATE)
RATE_TOL = 0.05      # a run outside +-5 % of RATE is not used (§42.4 rule 2)
QUIET_MAX = 15.0     # plain runs: the harness's quiet-gate limit, applied here (§42.4 rule 2)
TOTAL = 3000
ARMS = ("of", "fn", "kn", "owcli", "owdrv")
NAMES = {"of": "OpenFaaS", "fn": "Fn", "kn": "Knative", "owcli": "OpenWhisk standalone, default log collector",
         "owdrv": "OpenWhisk standalone, driver log store"}
BOOT_N, SEED = 5000, 42


AMEND = None        # "42.9": light platforms at 300 requests/s (set by main or the tests through use_amend)


def use_amend(amend):
    """Switch to an amendment session (runbook §42.9), or back to efee_ with None."""
    global AMEND, PFX, ARMS, RATE, TOTAL
    if amend not in (None, "42.9"):
        raise SystemExit("unknown amendment %r (known: 42.9; 42.8 was withdrawn before data)" % amend)
    AMEND = amend
    PFX = "efee_amend42_9_" if amend else "efee_"
    ARMS = ("of", "fn", "kn") if amend else ("of", "fn", "kn", "owcli", "owdrv")
    RATE, TOTAL = (300.0, 15000) if amend else (60.0, 3000)


def steps():
    """The session's run order, as tools/run_final.sh builds EFEE_STEPS."""
    out, k = [], 1
    passes = ((1, ("of", "fn", "kn")), (2, ("kn", "fn", "of")), (3, ("of", "fn", "kn"))) if AMEND else \
        ((1, ("of", "fn", "kn", "owcli", "owdrv")), (2, ("owdrv", "owcli", "kn", "fn", "of")))
    for pas, plats in passes:
        if pas == 1:
            out.append(("plain", "%02d" % k)); k += 1
        for p in plats:
            out.append(("plat", p, pas))
            out.append(("plain", "%02d" % k)); k += 1
    return out


def brackets():
    """{(arm, pass): (plain block before, plain block after)}"""
    s, b = steps(), {}
    for i, x in enumerate(s):
        if x[0] == "plat":
            b[(x[1], x[2])] = (s[i - 1][1], s[i + 1][1])
    return b


def rate_ok(rps):
    return rps is not None and abs(rps - RATE) <= RATE_TOL * RATE


def plain_runs(res, block):
    f = os.path.join(res, "%splain_%s" % (PFX, block), "summary.json")
    if not os.path.exists(f):
        return None
    s = json.load(open(f))
    out = []
    for r in s.get("runs", []):
        if "error" in r or r.get("mj_inv_probe") is None:
            continue
        if r.get("ok") != s.get("total", TOTAL) or r.get("quiet_busy_pct") is None \
                or r["quiet_busy_pct"] > QUIET_MAX or not rate_ok(r.get("rps")):
            continue
        out.append({"e": r["mj_inv_probe"], "docker": r.get("docker_ms_inv_idle_sub"),
                    "host": r["fn_ms_inv_idle_sub"] + r["host_outside_ms_inv_idle_sub"],
                    "p50": r.get("p50_ms"), "rps": r["rps"]})
    return out


def platform_runs(res, arm, pas):
    """Usable runs of the passing attempt of efee_<arm>_<pass>, or None (missing leg)."""
    for st in ("%s%s_%d" % (PFX, arm, pas), "%s%s_%d_r2" % (PFX, arm, pas)):
        acc_f = glob.glob(os.path.join(res, "*_cpubound_lock_%s" % st, "acceptance.json"))
        if not acc_f:
            continue
        acc = json.load(open(acc_f[0]))
        if not acc.get("leg_gates_ok") or not acc.get("usable_runs"):
            continue
        probe = glob.glob(os.path.join(res, "idle_probe_%s" % st, "*", "summary.json"))
        if not probe:
            continue
        p = json.load(open(probe[0]))
        if p.get("e_rapl_j") is None:
            continue
        pw, ph = p["e_rapl_j"] / p["wall_s"], p["host_cpu_sec"] / p["wall_s"]
        p_cp = p["cpu_sec"]["control_plane"] / p["wall_s"]
        p_dd = p["docker_daemons_cpu_sec"] / p["wall_s"] if p.get("docker_daemons_cpu_sec") is not None else None
        keep = set(acc["usable_runs"])
        runs = json.load(open(os.path.join(os.path.dirname(acc_f[0]), "runs.json")))
        out = []
        for i, r in enumerate(runs):
            if "run_%d" % (i + 1) not in keep or not r.get("successes") or r.get("e_rapl_j") is None:
                continue
            if not rate_ok(r.get("throughput_rps")):
                continue
            n, hw = r["successes"], r.get("host_window_s", r["wall_s"])
            out.append({"e": (r["e_rapl_j"] - pw * r["wall_s"]) / n * 1000,
                        "host": (r["host_cpu_sec"] - ph * hw) / n * 1000,
                        "cp": (r["cpu_sec"]["control_plane"] - p_cp * hw) / n * 1000,
                        "docker": ((r["docker_daemons_cpu_sec"] - p_dd * hw) / n * 1000
                                   if p_dd is not None and r.get("docker_daemons_cpu_sec") is not None else None),
                        "p50": r.get("latency_ms", {}).get("p50"), "rps": r["throughput_rps"]})
        return {"stamp": st, "runs": out}
    return None


def med(v):
    return statistics.median(v) if v else None


def boot(groups, fn, rng):
    """95 % percentile interval of fn(resampled groups)."""
    vals = sorted(fn([[g[rng.randrange(len(g))] for _ in g] for g in groups]) for _ in range(BOOT_N))
    return vals[int(0.025 * BOOT_N)], vals[int(0.975 * BOOT_N) - 1]


def analyse(res):
    rng = random.Random(SEED)
    br = brackets()
    blocks = {x[1]: plain_runs(res, x[1]) for x in steps() if x[0] == "plain"}
    arms = {}
    for a in ARMS:
        legs, plat, plain = [], [], []
        for pas in sorted(p for (x, p) in br if x == a):
            lg = platform_runs(res, a, pas)
            if not lg or not lg["runs"]:
                legs.append({"pass": pas, "stamp": lg["stamp"] if lg else None, "missing": True})
                continue
            pl = [r for b in br[(a, pas)] for r in (blocks.get(b) or [])]
            fee = (med([r["e"] for r in lg["runs"]]) - med([r["e"] for r in pl])) if pl else None
            legs.append({"pass": pas, "stamp": lg["stamp"], "runs": len(lg["runs"]),
                         "plain_blocks": list(br[(a, pas)]), "plain_runs": len(pl),
                         "energy_fee_mj": fee})
            plat += lg["runs"]; plain += pl
        if not plat or not plain:
            arms[a] = {"name": NAMES[a], "missing": True, "legs": legs}
            continue
        pe, ne = [r["e"] for r in plat], [r["e"] for r in plain]
        ph, nh = [r["host"] for r in plat], [r["host"] for r in plain]
        efee, cfee = med(pe) - med(ne), med(ph) - med(nh)
        cp = med([r["cp"] for r in plat])
        pd = med([r["docker"] for r in plat if r["docker"] is not None])
        nd = med([r["docker"] for r in plain if r["docker"] is not None])
        dfee = pd - nd if pd is not None and nd is not None else None
        arms[a] = {"name": NAMES[a], "legs": legs, "platform_runs": len(plat), "plain_runs": len(plain),
                   "platform_mj": med(pe), "plain_mj": med(ne),
                   "platform_mj_range": [min(pe), max(pe)], "plain_mj_range": [min(ne), max(ne)],
                   "energy_fee_mj": efee,
                   "energy_fee_ci95": boot([pe, ne], lambda g: med(g[0]) - med(g[1]), rng),
                   "cpu_fee_ms": cfee,
                   "cp_ms": cp,
                   "platform_docker_ms": pd, "plain_docker_ms": nd, "docker_fee_ms": dfee,
                   "rest_ms": cfee - cp - dfee if dfee is not None else None,
                   "j_per_cpu_s": efee / cfee if cfee and cfee > 0 else None,
                   "latency_fee_ms": (med([r["p50"] for r in plat if r["p50"] is not None])
                                      - med([r["p50"] for r in plain if r["p50"] is not None])),
                   "_pe": pe, "_ne": ne}
    ok = lambda a: a in arms and not arms[a].get("missing")

    pred = {}
    if AMEND:
        # §42.9: R1 every fee interval above 0; R2 Knative's fee the largest; R3 every fee below 10 mJ.
        # P1-P4 keep their efee_ verdicts. Paper wording per the §42.9 reporting rule.
        ev = [a for a in ARMS if ok(a)]
        for a in ev:
            lo, hi = arms[a]["energy_fee_ci95"]
            arms[a]["paper"] = ("%.1f mJ (%.1f to %.1f)" % (arms[a]["energy_fee_mj"], lo, hi) if lo > 0
                                else "not resolved, below %.1f mJ" % max(hi, 0.0))
        r1 = {a: arms[a]["energy_fee_ci95"][0] > 0 for a in ev}
        pred["R1"] = {"rule": "every light platform's energy fee 95 % interval above 0", "per_arm": r1,
                      "verdict": "missing" if len(ev) < len(ARMS) else "holds" if all(r1.values()) else "fails"}
        pred["R2"] = ({"rule": "Knative's fee the largest of the three",
                       "values": [arms[a]["energy_fee_mj"] for a in ARMS],
                       "verdict": "holds" if all(arms["kn"]["energy_fee_mj"] > arms[a]["energy_fee_mj"]
                                                 for a in ("of", "fn")) else "fails"}
                      if len(ev) == len(ARMS) else {"verdict": "missing"})
        r3 = {a: arms[a]["energy_fee_mj"] < 10 for a in ev}
        pred["R3"] = {"rule": "every fee below 10 mJ per request", "per_arm": r3,
                      "verdict": "missing" if len(ev) < len(ARMS) else "holds" if all(r3.values()) else "fails"}
    else:
        ev = [a for a in ARMS if ok(a)]
    if not AMEND:
        p1 = {a: arms[a]["energy_fee_ci95"][0] > 0 for a in ev}
        pred["P1"] = {"rule": "every arm's energy fee 95 % interval above 0",
                      "per_arm": p1, "verdict": ("holds" if ev and all(p1.values()) and len(ev) == len(ARMS)
                                                 else "fails" if not all(p1.values()) else "incomplete")}
        if ok("kn") and ok("of") and ok("fn"):
            k, o, f = (arms[x]["energy_fee_mj"] for x in ("kn", "of", "fn"))
            pred["P2"] = {"rule": "Knative fee >= 2 x OpenFaaS fee and >= 2 x Fn fee",
                          "values": [k, o, f], "verdict": "holds" if k >= 2 * o and k >= 2 * f else "fails"}
        else:
            pred["P2"] = {"verdict": "missing"}
        if ok("kn") and ok("of") and arms["kn"]["j_per_cpu_s"] and arms["of"]["j_per_cpu_s"]:
            rk, ro = arms["kn"]["j_per_cpu_s"], arms["of"]["j_per_cpu_s"]
            pred["P3"] = {"rule": "Knative J per added host CPU-second >= 1.5 x OpenFaaS's",
                          "values": [rk, ro], "verdict": "holds" if rk >= 1.5 * ro else "fails"}
        else:
            pred["P3"] = {"verdict": "missing"}
        if ok("owcli") and ok("owdrv"):
            c, d = arms["owcli"], arms["owdrv"]
            diff = c["energy_fee_mj"] - d["energy_fee_mj"]
            ci = boot([c["_pe"], c["_ne"], d["_pe"], d["_ne"]],
                      lambda g: (med(g[0]) - med(g[1])) - (med(g[2]) - med(g[3])), rng)
            pred["P4"] = {"rule": "OpenWhisk cli fee - driver fee >= 20 mJ and its 95 % interval above 0",
                          "value": diff, "ci95": ci, "verdict": "holds" if diff >= 20 and ci[0] > 0 else "fails"}
        else:
            pred["P4"] = {"verdict": "missing"}

    plain_med = {b: med([r["e"] for r in v]) if v else None for b, v in blocks.items()}
    for a in arms.values():
        a.pop("_pe", None); a.pop("_ne", None)
    return {"rate_rps": RATE, "arms": arms, "predictions": pred,
            "plain_blocks": {b: {"usable_runs": len(v) if v is not None else None, "median_mj": plain_med[b]}
                             for b, v in blocks.items()}}


def md(d):
    f = lambda x, n=1: "—" if x is None else ("%%.%df" % n) % x
    L = ["# Energy fee session (runbook §42%s)" % (", amendment %s" % AMEND if AMEND else ""), "",
         "Fixed rate %.0f requests/s, c = %d, %s. Per request, medians over usable runs."
         % (d["rate_rps"], 4 if AMEND else 1, "io_noop" if AMEND else "io_sleep"), "",
         "| platform | runs (platform / plain) | platform mJ | plain mJ | energy fee mJ (95 % interval) | "
         "CPU fee ms | J per CPU-s | cp ms | latency fee ms | fee per pass |",
         "|---|---|---|---|---|---|---|---|---|---|"]
    S = ["", "Where the added host CPU goes (ms per request; measured CPU, descriptive, §42.6):", "",
         "| platform | CPU fee | cp | Docker fee (platform − plain) | rest (kernel, function, load generator) |",
         "|---|---|---|---|---|"]
    for a in ARMS:
        x = d["arms"].get(a, {})
        if x.get("missing") or not x:
            L.append("| %s | missing | | | | | | | | |" % NAMES[a]); continue
        L.append("| %s | %d / %d | %s | %s | %s (%s to %s) | %s | %s | %s | %s | %s |" % (
            x["name"], x["platform_runs"], x["plain_runs"], f(x["platform_mj"]), f(x["plain_mj"]),
            f(x["energy_fee_mj"]), f(x["energy_fee_ci95"][0]), f(x["energy_fee_ci95"][1]),
            f(x["cpu_fee_ms"], 2), f(x["j_per_cpu_s"]), f(x["cp_ms"], 2), f(x["latency_fee_ms"], 2),
            " / ".join(f(l.get("energy_fee_mj")) if not l.get("missing") else "missing" for l in x["legs"])))
        S.append("| %s | %s | %s | %s (%s − %s) | %s |" % (
            x["name"], f(x["cpu_fee_ms"], 2), f(x["cp_ms"], 2), f(x["docker_fee_ms"], 2),
            f(x["platform_docker_ms"], 2), f(x["plain_docker_ms"], 2), f(x["rest_ms"], 2)))
    L += S
    if AMEND:
        L += ["", "Paper wording (§42.9 reporting rule): " + "; ".join(
            "%s %s" % (NAMES[a], d["arms"][a]["paper"]) for a in ARMS if d["arms"].get(a, {}).get("paper"))]
    L += ["", "| prediction | verdict |", "|---|---|"]
    for k, v in d["predictions"].items():
        L.append("| %s %s | **%s** |" % (k, v.get("rule", ""), v["verdict"]))
    L += ["", "Plain blocks, median mJ per request: " + ", ".join(
        "%s %s" % (b, f(v["median_mj"])) for b, v in sorted(d["plain_blocks"].items()))]
    return "\n".join(L) + "\n"


def main():
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    ap = argparse.ArgumentParser()
    ap.add_argument("--res", default=os.path.join(repo, "results"))
    ap.add_argument("--out", default=None)
    ap.add_argument("--amend", default=None, help="42.8: the OpenFaaS-only clean session")
    a = ap.parse_args()
    use_amend(a.amend)
    out = a.out or os.path.join(a.res, PFX + "analysis")
    d = analyse(a.res)
    os.makedirs(out, exist_ok=True)
    json.dump(d, open(os.path.join(out, "efee.json"), "w"), indent=1, sort_keys=True)
    open(os.path.join(out, "efee.md"), "w").write(md(d))
    print(md(d))


if __name__ == "__main__":
    main()
