"""Energy fee session (runbook §42): the driver's plan and the analysis agree, and the fee arithmetic
is right on synthetic legs."""
import json
import os
import subprocess
import sys
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "tools"))
import efee_analysis as E  # noqa: E402


def _plain(res, block, e, host=0.5, n=3, rps=None, quiet=5.0, docker=0.1):
    d = os.path.join(res, "%splain_%s" % (E.PFX, block))
    os.makedirs(d)
    rps = E.RATE if rps is None else rps
    runs = [{"run": i + 1, "ok": E.TOTAL, "requests": E.TOTAL, "rps": rps, "quiet_busy_pct": quiet,
             "mj_inv_probe": e + 0.1 * i, "fn_ms_inv_idle_sub": host / 2,
             "host_outside_ms_inv_idle_sub": host / 2, "p50_ms": 5.5,
             "docker_ms_inv_idle_sub": docker} for i in range(n)]
    json.dump({"total": E.TOTAL, "runs": runs}, open(os.path.join(d, "summary.json"), "w"))


def _leg(res, plat, stamp, e, host=1.0, rps=None, n=5, docker=0.4):
    """A leg whose runs have energy e and host CPU host per request, idle power 0 W."""
    d = os.path.join(res, "%s_cpubound_lock_%s" % (plat, stamp))
    os.makedirs(d)
    rps = E.RATE if rps is None else rps
    json.dump({"leg_gates_ok": True, "usable_runs": ["run_%d" % (i + 1) for i in range(n)]},
              open(os.path.join(d, "acceptance.json"), "w"))
    runs = [{"successes": 3000, "wall_s": 50.0, "host_window_s": 50.0, "throughput_rps": rps,
             "e_rapl_j": (e + 0.1 * i) * 3, "host_cpu_sec": host * 3,
             "cpu_sec": {"control_plane": 0.3 * 3, "function": 0.5}, "latency_ms": {"p50": 6.0},
             "docker_daemons_cpu_sec": docker * 3 + 0.02 * 50}
            for i in range(n)]
    json.dump(runs, open(os.path.join(d, "runs.json"), "w"))
    p = os.path.join(res, "idle_probe_%s" % stamp, "x")
    os.makedirs(p)
    json.dump({"e_rapl_j": 0.0, "wall_s": 60.0, "host_cpu_sec": 0.0, "cpu_sec": {"control_plane": 0.0},
               "docker_daemons_cpu_sec": 0.02 * 60},   # 0.02 idle cores, subtracted per run
              open(os.path.join(p, "summary.json"), "w"))


class TestEfee(unittest.TestCase):
    def test_analysis_order_matches_the_driver_plan(self):
        env = dict(os.environ, SAQEF_POWER_PROBE_S="0")
        out = subprocess.run(["bash", os.path.join(REPO, "tools", "run_final.sh"), "--dry-run", "--workload", "efee"],
                             capture_output=True, text=True, env=env).stdout
        plan = [l.split(":")[0].strip() for l in out.splitlines()
                if l.strip().startswith("efee_") and not l.strip().startswith("efee_calib")]
        want = ["efee_plain_%s" % s[1] if s[0] == "plain" else "efee_%s_%d" % (s[1], s[2]) for s in E.steps()]
        self.assertEqual(plan, want)
        self.assertEqual(len(want), 21)
        for (a, pas), (b0, b1) in E.brackets().items():   # every leg has a plain block on each side
            i = want.index("efee_%s_%d" % (a, pas))
            self.assertEqual((want[i - 1], want[i + 1]), ("efee_plain_%s" % b0, "efee_plain_%s" % b1))
        self.assertTrue(all("SAQEF_QPS=60" in l for l in out.splitlines() if l.strip().startswith(("efee_of", "efee_fn", "efee_kn", "efee_ow"))))
        self.assertIn("SAQEF_OW_LOGSTORE=cli", out)
        self.assertIn("SAQEF_OW_LOGSTORE=driver", out)
        self.assertEqual(E.RATE, 60.0)
        rf = open(os.path.join(REPO, "tools", "run_final.sh")).read()
        self.assertIn("EFEE_RATE=60 ", rf)
        self.assertIn("efee) MAX_H=6 ;;", open(os.path.join(REPO, "tools", "go.sh")).read())

    def test_fee_and_rate_filter(self):
        with tempfile.TemporaryDirectory() as res:
            for s in E.steps():
                if s[0] == "plain":
                    _plain(res, s[1], 10.0)
            long = {"of": "openfaas", "fn": "fn", "kn": "knative", "owcli": "openwhisk", "owdrv": "openwhisk"}
            fee = {"of": 6.0, "fn": 3.0, "kn": 20.0, "owcli": 60.0, "owdrv": 25.0}
            for a in E.ARMS:
                for pas in (1, 2):
                    _leg(res, long[a], "efee_%s_%d" % (a, pas), 10.0 + fee[a], host=0.5 + fee[a] / 10)
            d = E.analyse(res)
            for a in E.ARMS:
                # medians: platform runs e + 0.2 (5 runs, +0.1 each), plain runs e + 0.1 (3 runs)
                self.assertAlmostEqual(d["arms"][a]["energy_fee_mj"], fee[a] + 0.1, places=6)
                self.assertAlmostEqual(d["arms"][a]["cpu_fee_ms"], fee[a] / 10, places=6)
                self.assertGreater(d["arms"][a]["energy_fee_ci95"][0], 0)
                # Docker: platform 0.4 ms after idle subtraction, plain 0.1 -> fee 0.3; cp 0.3
                self.assertAlmostEqual(d["arms"][a]["docker_fee_ms"], 0.3, places=6)
                self.assertAlmostEqual(d["arms"][a]["cp_ms"], 0.3, places=6)
                self.assertAlmostEqual(d["arms"][a]["rest_ms"], fee[a] / 10 - 0.6, places=6)
            self.assertIn("Docker fee", E.md(d))
            self.assertEqual(d["predictions"]["P1"]["verdict"], "holds")
            self.assertEqual(d["predictions"]["P2"]["verdict"], "holds")
            self.assertEqual(d["predictions"]["P3"]["verdict"], "fails")   # same J per CPU-s by construction
            self.assertEqual(d["predictions"]["P4"]["verdict"], "holds")

    def test_off_rate_runs_and_missing_legs(self):
        with tempfile.TemporaryDirectory() as res:
            for s in E.steps():
                if s[0] == "plain":
                    _plain(res, s[1], 10.0, rps=50.0 if s[1] == "02" else 60.0)
            _leg(res, "openfaas", "efee_of_1", 16.0, rps=45.0)   # every run off rate -> leg unusable
            _leg(res, "openfaas", "efee_of_2", 16.0)
            d = E.analyse(res)
            self.assertEqual(d["plain_blocks"]["02"]["usable_runs"], 0)
            self.assertEqual(d["arms"]["of"]["platform_runs"], 5)
            self.assertTrue(d["arms"]["of"]["legs"][0]["missing"])
            self.assertTrue(d["arms"]["kn"]["missing"])
            self.assertEqual(d["predictions"]["P2"]["verdict"], "missing")
            self.assertEqual(d["predictions"]["P1"]["verdict"], "incomplete")

    def test_docker_column_absent_in_old_records(self):
        """Records without the Docker counter (before §42.6) give None, not an error."""
        with tempfile.TemporaryDirectory() as res:
            for s in E.steps():
                if s[0] == "plain":
                    _plain(res, s[1], 10.0, docker=None)
            _leg(res, "openfaas", "efee_of_1", 16.0)
            d = E.analyse(res)
            self.assertIsNone(d["arms"]["of"]["docker_fee_ms"])
            self.assertIsNone(d["arms"]["of"]["rest_ms"])
            E.md(d)



class TestEfeeAmend429(unittest.TestCase):
    """Runbook §42.9: OpenFaaS, Fn, Knative at 300 requests/s, c = 4, 15000 per run, own prefix."""
    def setUp(self):
        E.use_amend("42.9")

    def tearDown(self):
        E.use_amend(None)

    def test_plan_matches_the_driver(self):
        env = dict(os.environ, SAQEF_POWER_PROBE_S="0")
        out = subprocess.run(["bash", os.path.join(REPO, "tools", "run_final.sh"), "--dry-run",
                              "--workload", "efee", "--amend", "42.9"], capture_output=True, text=True, env=env).stdout
        lines = [l.strip() for l in out.splitlines() if l.strip().startswith("efee_") and "calib" not in l]
        plan = [l.split(":")[0] for l in lines]
        want = [E.PFX + ("plain_%s" % s[1] if s[0] == "plain" else "%s_%d" % (s[1], s[2])) for s in E.steps()]
        self.assertEqual(plan, want)
        self.assertEqual(len(want), 19)   # 9 legs (3 passes) + 10 plain blocks
        self.assertEqual(want[:3], ["efee_amend42_9_plain_01", "efee_amend42_9_of_1", "efee_amend42_9_plain_02"])
        self.assertIn("swap handlers -> workloads/io_noop", out)
        for l in lines:
            self.assertIn("300", l); self.assertIn("15000", l); self.assertIn("io_noop", l)
            self.assertTrue("--concurrency 4" in l or "c = 4" in l, l)
        self.assertIn("efee_amend42_9_calib: idle_w for bare, openfaas,fn,knative", out)
        g = open(os.path.join(REPO, "tools", "go.sh")).read()
        self.assertIn('"$REPO"/results/efee_amend*_session', g)
        self.assertIn("efee:42.9 ] && MAX_H=5", g)
        r = subprocess.run(["bash", os.path.join(REPO, "tools", "run_final.sh"), "--dry-run",
                            "--workload", "efee", "--amend", "42.8"], capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 2)   # withdrawn before data

    def test_predictions_and_paper_wording(self):
        with tempfile.TemporaryDirectory() as res:
            for s in E.steps():
                if s[0] == "plain":
                    _plain(res, s[1], 10.0)
            long = {"of": "openfaas", "fn": "fn", "kn": "knative"}
            fee = {"of": 2.0, "fn": 1.0, "kn": 4.0}
            for a in E.ARMS:
                for pas in (1, 2, 3):
                    _leg(res, long[a], "%s%s_%d" % (E.PFX, a, pas), 10.0 + fee[a], host=1.0)
            d = E.analyse(res)
            self.assertEqual(sorted(d["predictions"]), ["R1", "R2", "R3"])
            self.assertEqual(d["rate_rps"], 300.0)
            self.assertEqual(d["predictions"]["R1"]["verdict"], "holds")
            self.assertEqual(d["predictions"]["R2"]["verdict"], "holds")
            self.assertEqual(d["predictions"]["R3"]["verdict"], "holds")
            self.assertTrue(d["arms"]["kn"]["paper"].startswith("4.1 mJ"))
            self.assertIn("amendment 42.9", E.md(d))

    def test_unresolved_fee_is_worded_as_an_upper_bound(self):
        with tempfile.TemporaryDirectory() as res:
            for s in E.steps():
                if s[0] == "plain":
                    _plain(res, s[1], 10.0)
            for a, lg in (("of", "openfaas"), ("fn", "fn"), ("kn", "knative")):
                for pas in (1, 2, 3):
                    _leg(res, lg, "%s%s_%d" % (E.PFX, a, pas), 9.0 if a == "fn" else 12.0)
            d = E.analyse(res)
            self.assertEqual(d["arms"]["fn"]["paper"], "not resolved, below 0.0 mJ")
            self.assertEqual(d["predictions"]["R1"]["verdict"], "fails")
            self.assertNotIn("-", d["arms"]["fn"]["paper"])

    def test_rate_rule_uses_300(self):
        with tempfile.TemporaryDirectory() as res:
            for s in E.steps():
                if s[0] == "plain":
                    _plain(res, s[1], 10.0, rps=60.0)      # efee_'s rate: off by far at 300
            d = E.analyse(res)
            self.assertEqual(d["plain_blocks"]["01"]["usable_runs"], 0)
            self.assertEqual(d["predictions"]["R1"]["verdict"], "missing")


if __name__ == "__main__":
    unittest.main()
