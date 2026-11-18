"""Yosys formal RTL-vs-synthesized-netlist equivalence check (#14)."""

from __future__ import annotations

from pathlib import Path
import subprocess

REPO_ROOT = Path(__file__).resolve().parent.parent


def check_equiv(top_mod: str, files: list[str]) -> None:
    reads = " ".join(f"read_verilog {f};" for f in files)
    script = (
        f"{reads} hierarchy -top {top_mod}; proc; flatten; design -stash gold; "
        f"{reads} synth -top {top_mod} -flatten; design -stash gate; "
        f"design -copy-from gold -as gold {top_mod}; "
        f"design -copy-from gate -as gate {top_mod}; "
        f"equiv_make gold gate equiv; "
        f"async2sync equiv; "
        f"equiv_simple -undef; equiv_induct; equiv_status -assert"
    )
    proc = subprocess.run(
        ["yosys", "-q", "-p", script],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"Equivalence check failed for {top_mod}:\n{proc.stdout}\n{proc.stderr}")
    print(f"EQUIV PASS: {top_mod}")


if __name__ == "__main__":
    check_equiv("skid_buf", ["rtl/skid_buf.v"])
    check_equiv("controller", ["rtl/controller.v"])
    check_equiv("mbist", ["rtl/mbist.v"])
