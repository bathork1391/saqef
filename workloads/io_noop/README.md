# W5-family handlers, no-op arm (runbook §42.9)

SAQEF_IO = "noop": each call returns at once, with no wait and no work; the reply still names the arm
(`io=noop us=... fs=...`). Used by the energy fee redo (runbook §42.9) so that what a platform adds per
request sits on the smallest possible function. Identical to the four W5 arms except that one line
(tests/test_saqef_cli.py checks it). `tools/workload.sh swap io_noop` copies the four files over the
CPU-bound handlers; `restore` puts those back. Unmeasured check: `tools/workload.sh probe-io noop`.
