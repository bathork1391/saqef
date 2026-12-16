#!/usr/bin/env python3
"""Post hoc check for the energy fee at 300 requests/s (runbook §42.10; no verdict): how much the fee
depends on which idle power is subtracted.

  probe        each leg's own idle probe, right after its runs: the cited basis, tools/efee_analysis.py
  calibration  the session's idle calibration, before any leg, on a freshly deployed platform
               (state "bare" for plain Docker)
  total        nothing subtracted: includes the platform's own idle power, valid only at this rate

Run after `efee_analysis.py --amend 42.9`; same runs, same bootstrap (over runs, 5000, seed 42).

    python3 tools/efee_idle_basis.py [--res results]
    python3 tools/efee_idle_basis.py --openwhisk     the total only, for the two OpenWhisk standalone arms of
                                                     efee_ (60 requests/s); run after `efee_analysis.py`
"""
import argparse
import glob
import json
import os
import random
import re

import efee_analysis as E

STATE = {"of": "openfaas", "fn": "fn", "kn": "knative"}


def calib_w(res, state):
    f = os.path.join(res, "idle_w_calibration", "lock_%scalib" % E.PFX, "idle_w_%s.txt" % state)
    return float(re.search(r"median\D*([0-9.]+)", open(f).read()).group(1))


def fee(x, y):
    f = lambda g: E.med(g[0]) - E.med(g[1])
    return {"fee_mj": f([x, y]), "ci95": list(E.boot([x, y], f, random.Random(E.SEED)))}


def openwhisk_total(res):
    """Total (no idle subtracted) for owcli and owdrv of efee_, over the runs efee_analysis.py uses."""
    E.use_amend(None)
    br = E.brackets()
    out = {"note": "Post hoc (runbook §42.10), no verdict. total = no idle subtracted, valid only at this session's "
                   "rate. Written by tools/efee_idle_basis.py --openwhisk.", "rate_rps": E.RATE, "arms": {}}
    for a in ("owcli", "owdrv"):
        tot, ptot, idle, pidle = [], [], [], []
        for pas in (1, 2):
            lg = E.platform_runs(res, a, pas)
            st = lg["stamp"]
            p = json.load(open(glob.glob(os.path.join(res, "idle_probe_%s" % st, "*", "summary.json"))[0]))
            idle.append(p["e_rapl_j"] / p["wall_s"])
            d = glob.glob(os.path.join(res, "*_cpubound_lock_%s" % st))[0]
            keep = json.load(open(os.path.join(d, "acceptance.json")))["usable_runs"]
            runs = [r for i, r in enumerate(json.load(open(os.path.join(d, "runs.json")))) if "run_%d" % (i + 1) in keep]
            assert len(runs) == len(lg["runs"]), "runs dropped by the rate rule in %s: not handled here" % st
            tot += [r["e_rapl_j"] / r["successes"] * 1e3 for r in runs]
            for b in br[(a, pas)]:
                s = json.load(open(os.path.join(res, "%splain_%s" % (E.PFX, b), "summary.json")))
                assert len(s["runs"]) == len(E.plain_runs(res, b)), "unusable plain runs in %s" % b
                pidle.append(s["idle_probe"]["package_w"])
                ptot += [r["energy_j"] / r["ok"] * 1e3 for r in s["runs"]]
        out["arms"][a] = {"name": E.NAMES[a], "platform_mj": E.med(tot), "plain_mj": E.med(ptot),
                          "platform_runs": len(tot), "plain_runs": len(ptot), "total": fee(tot, ptot),
                          "idle_probe_w": idle, "plain_idle_probe_w": E.med(pidle)}
    dst = os.path.join(res, "efee_analysis", "posthoc_openwhisk_total.json")
    with open(dst, "w") as fh:
        json.dump(out, fh, indent=1, ensure_ascii=False)
        fh.write("\n")
    print("wrote", dst)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--res", default="results")
    ap.add_argument("--openwhisk", action="store_true")
    args = ap.parse_args()
    res = args.res
    if args.openwhisk:
        return openwhisk_total(res)
    E.use_amend("42.9")
    br, bare = E.brackets(), calib_w(res, "bare")
    out = {"note": "Post hoc (runbook §42.10), no verdict. calibration = the pre-session idle calibration subtracted "
                   "instead of each leg's own idle probe; total = no idle subtracted. Written by tools/efee_idle_basis.py.",
           "calibration_idle_w": {"bare": bare}, "arms": {}}
    probe = {}
    for a in E.ARMS:
        w = out["calibration_idle_w"][a] = calib_w(res, STATE[a])
        tot, ptot, cal, pcal, idle, pidle, pe, ne = [], [], [], [], [], [], [], []
        for pas in (1, 2, 3):
            lg = E.platform_runs(res, a, pas)
            st = lg["stamp"]
            pe += [r["e"] for r in lg["runs"]]
            p = json.load(open(glob.glob(os.path.join(res, "idle_probe_%s" % st, "*", "summary.json"))[0]))
            idle.append(p["e_rapl_j"] / p["wall_s"])
            runs = json.load(open(glob.glob(os.path.join(res, "*_cpubound_lock_%s" % st, "runs.json"))[0]))
            assert len(runs) == len(lg["runs"]), "unusable runs in %s: not handled here" % st
            for r in runs:
                tot.append(r["e_rapl_j"] / r["successes"] * 1e3)
                cal.append((r["e_rapl_j"] - w * r["wall_s"]) / r["successes"] * 1e3)
            for b in br[(a, pas)]:
                ne += [r["e"] for r in E.plain_runs(res, b)]
                s = json.load(open(os.path.join(res, "%splain_%s" % (E.PFX, b), "summary.json")))
                pidle.append(s["idle_probe"]["package_w"])
                for r in s["runs"]:
                    ptot.append(r["energy_j"] / r["ok"] * 1e3)
                    pcal.append((r["energy_j"] - bare * r["window_s"]) / r["ok"] * 1e3)
        probe[a] = (pe, ne)
        out["arms"][a] = {"name": E.NAMES[a], "calibration": fee(cal, pcal), "total": fee(tot, ptot),
                          "idle_probe_w": idle, "plain_idle_probe_w": E.med(pidle)}
    g = [*probe["kn"], *probe["of"]]
    f = lambda g: (E.med(g[0]) - E.med(g[1])) - (E.med(g[2]) - E.med(g[3]))
    out["kn_minus_of_probe_basis"] = {"mj": f(g), "ci95": list(E.boot(g, f, random.Random(E.SEED)))}
    dst = os.path.join(res, "%sanalysis" % E.PFX, "posthoc_idle_basis.json")
    with open(dst, "w") as fh:
        json.dump(out, fh, indent=1, ensure_ascii=False)
        fh.write("\n")
    print("wrote", dst)


if __name__ == "__main__":
    main()
