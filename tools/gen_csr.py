"""Generate sw/systolic_regs.h and docs/CSR_MAP.md from sw/regs.yaml."""

from __future__ import annotations

from pathlib import Path
import re

REPO_ROOT = Path(__file__).resolve().parent.parent
YAML_PATH = REPO_ROOT / "sw" / "regs.yaml"
HDR_PATH = REPO_ROOT / "sw" / "systolic_regs.h"
DOC_PATH = REPO_ROOT / "docs" / "CSR_MAP.md"


def parse_regs_yaml(path: Path) -> list[dict[str, str]]:
    regs: list[dict[str, str]] = []
    cur: dict[str, str] | None = None
    for raw_line in path.read_text().splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("- name:"):
            if cur is not None:
                regs.append(cur)
            cur = {"name": line.split(":", 1)[1].strip()}
        elif cur is not None and ":" in line:
            k, v = line.split(":", 1)
            cur[k.strip()] = v.strip().strip('"')
    if cur is not None:
        regs.append(cur)
    return regs


def main() -> None:
    regs = parse_regs_yaml(YAML_PATH)

    hdr_lines = [
        "/* Auto-generated from sw/regs.yaml by tools/gen_csr.py. Do not edit manually. */",
        "#ifndef SYSTOLIC_REGS_H",
        "#define SYSTOLIC_REGS_H",
        "",
        "#include <stdint.h>",
        "",
    ]
    for r in regs:
        hdr_lines.append(f"#define SYSTOLIC_REG_{r['name']:<18} {r['offset']}U  /* {r['access']}: {r['desc']} */")
    hdr_lines.extend([
        "",
        "/* CTRL register bitfields */",
        "#define SYSTOLIC_CTRL_START        (1U << 0)",
        "#define SYSTOLIC_CTRL_B_STAT       (1U << 1)",
        "#define SYSTOLIC_CTRL_W_INT4       (1U << 2)",
        "#define SYSTOLIC_CTRL_REQUANT_EN   (1U << 3)",
        "#define SYSTOLIC_CTRL_RND_SHIFT    4U",
        "#define SYSTOLIC_CTRL_PER_CH_EN    (1U << 6)",
        "#define SYSTOLIC_CTRL_LUT_EN       (1U << 7)",
        "#define SYSTOLIC_CTRL_ASYM_EN      (1U << 8)",
        "#define SYSTOLIC_CTRL_PERF_SNAP    (1U << 9)",
        "#define SYSTOLIC_CTRL_PERF_CLR     (1U << 10)",
        "",
        "/* STATUS register bitfields */",
        "#define SYSTOLIC_STATUS_BUSY       (1U << 0)",
        "#define SYSTOLIC_STATUS_READY      (1U << 1)",
        "#define SYSTOLIC_STATUS_DONE       (1U << 2)",
        "#define SYSTOLIC_STATUS_ERR_CFG    (1U << 3)",
        "",
        "#endif /* SYSTOLIC_REGS_H */",
        "",
    ])
    HDR_PATH.write_text("\n".join(hdr_lines))

    doc_lines = [
        "# CSR Register Map",
        "",
        "*Auto-generated from [sw/regs.yaml](../sw/regs.yaml) by [tools/gen_csr.py](../tools/gen_csr.py).* ",
        "",
        "| Offset | Name | Access | Reset | Description |",
        "|---|---|---|---|---|",
    ]
    for r in regs:
        doc_lines.append(f"| `{r['offset']}` | `{r['name']}` | {r['access']} | `{r['reset']}` | {r['desc']} |")
    doc_lines.append("")
    DOC_PATH.write_text("\n".join(doc_lines))
    print(f"Generated {HDR_PATH} and {DOC_PATH} ({len(regs)} registers).")


if __name__ == "__main__":
    main()
