"""Cycle-accurate performance & roofline model for the INT8 systolic accelerator (#33).

Models:
- Per-tile load, compute, requant, and drain latencies (2-engine vs 3-engine)
- Tiled GEMM (M, K, N) with A-stationary, B-stationary, and naive loop orders
- Hardware K-accumulation (skipping intermediate drains) and INT4 weight mode
- Roofline utilization vs theoretical compute/bandwidth bounds
"""

from __future__ import annotations

import argparse
import math
from dataclasses import dataclass


@dataclass
class ArchConfig:
    n_arr: int = 4
    bw: int = 8
    max_k: int = 256
    three_engine: bool = False
    unpadded_load: bool = False


@dataclass
class GemmPerf:
    m: int
    k: int
    n: int
    total_cycles: int
    compute_cycles: int
    load_cycles: int
    drain_cycles: int
    total_macs: int
    bytes_loaded: int
    bytes_drained: int
    reuse_factor: float

    @property
    def array_util_pct(self) -> float:
        ideal_mac_cycles = self.total_macs / (self.total_cycles * 1.0) if self.total_cycles > 0 else 0.0
        # Caller normalizes by n_arr^2; helper provided on model
        return ideal_mac_cycles

    def util_pct(self, n_arr: int) -> float:
        if self.total_cycles == 0:
            return 0.0
        return 100.0 * self.total_macs / (self.total_cycles * n_arr * n_arr)


def tile_a_load_cycles(cfg: ArchConfig, k_len: int, m_rows: int | None = None) -> int:
    if cfg.unpadded_load and m_rows is not None and m_rows < cfg.n_arr:
        return math.ceil((m_rows * k_len) / cfg.bw)
    if cfg.bw >= cfg.n_arr:
        slices_per_beat = cfg.bw // cfg.n_arr
        return math.ceil(k_len / slices_per_beat)
    beats_per_slice = cfg.n_arr // cfg.bw
    return k_len * beats_per_slice


def tile_b_load_cycles(cfg: ArchConfig, k_len: int, w_int4: bool = False, n_cols: int | None = None) -> int:
    eff_bw = (2 * cfg.bw) if w_int4 else cfg.bw
    if cfg.unpadded_load and n_cols is not None and n_cols < cfg.n_arr:
        return math.ceil((n_cols * k_len) / eff_bw)
    if eff_bw >= cfg.n_arr:
        slices_per_beat = eff_bw // cfg.n_arr
        return math.ceil(k_len / slices_per_beat)
    beats_per_slice = cfg.n_arr // eff_bw
    return k_len * beats_per_slice


def tile_compute_cycles(cfg: ArchConfig, k_len: int) -> int:
    # C_CLEAR/C_PRIME (1) + C_COMPUTE (k_len + 2*(N-1))
    return 1 + k_len + 2 * (cfg.n_arr - 1)


def tile_drain_cycles(cfg: ArchConfig, requant_en: bool = False) -> int:
    c_words = cfg.n_arr * cfg.n_arr
    rq_cyc = (c_words + 5) if requant_en else 0
    if requant_en:
        dr_cyc = math.ceil(c_words / cfg.bw)
    else:
        words_per_beat = cfg.bw // 4
        dr_cyc = math.ceil(c_words / words_per_beat)
    return 1 + rq_cyc + dr_cyc + 1  # C_CAPTURE + [C_REQUANT] + C_DRAIN + C_DRAIN_WAIT


def simulate_gemm(
    cfg: ArchConfig,
    m: int,
    k: int,
    n: int,
    w_int4: bool = False,
    requant_en: bool = False,
    loop_order: str = "a_stationary",
) -> GemmPerf:
    """Simulate pipelined Loader || Compute [|| Drain] over a tiled (M, K, N) GEMM."""
    m_tiles = math.ceil(m / cfg.n_arr)
    n_tiles = math.ceil(n / cfg.n_arr)
    k_chunks = math.ceil(k / cfg.max_k)

    # Generate tile schedule
    tiles: list[tuple[int, int, int, bool, bool, bool]] = []
    if loop_order == "b_stationary" and k_chunks == 1:
        for nt in range(n_tiles):
            for mt in range(m_tiles):
                skip_b = mt > 0
                tiles.append((mt, nt, 0, False, skip_b, True))
    elif loop_order == "a_stationary" and k_chunks == 1:
        for mt in range(m_tiles):
            for nt in range(n_tiles):
                skip_a = nt > 0
                tiles.append((mt, nt, 0, skip_a, False, True))
    else:
        for mt in range(m_tiles):
            for nt in range(n_tiles):
                for kc in range(k_chunks):
                    drain_en = kc == (k_chunks - 1)
                    tiles.append((mt, nt, kc, False, False, drain_en))

    ldr_free = 0
    cmp_free = 0
    drn_free = 0
    c_bank_free = [0, 0]
    c_bank_idx = 0

    total_compute = 0
    total_load = 0
    total_drain = 0
    bytes_loaded = 0
    bytes_drained = 0
    loads_executed = 0

    for mt, nt, kc, skip_a, skip_b, drain_en in tiles:
        k_len = min(cfg.max_k, k - kc * cfg.max_k)
        m_rows = min(cfg.n_arr, m - mt * cfg.n_arr)
        n_cols = min(cfg.n_arr, n - nt * cfg.n_arr)

        a_cyc = 0 if skip_a else tile_a_load_cycles(cfg, k_len, m_rows)
        b_cyc = 0 if skip_b else tile_b_load_cycles(cfg, k_len, w_int4, n_cols)
        l_cyc = a_cyc + b_cyc
        if not skip_a:
            bytes_loaded += (m_rows if cfg.unpadded_load else cfg.n_arr) * k_len
            loads_executed += 1
        if not skip_b:
            b_bytes = ((n_cols if cfg.unpadded_load else cfg.n_arr) * k_len + (1 if w_int4 else 0)) // (2 if w_int4 else 1)
            bytes_loaded += b_bytes
            loads_executed += 1

        ldr_start = ldr_free
        ldr_end = ldr_start + l_cyc
        ldr_free = ldr_end

        c_cyc = tile_compute_cycles(cfg, k_len)
        d_cyc = tile_drain_cycles(cfg, requant_en) if drain_en else 0

        if cfg.three_engine:
            cmp_start = max(ldr_end, cmp_free, c_bank_free[c_bank_idx] if drain_en else 0)
            cmp_end = cmp_start + c_cyc + (1 if drain_en else 0)  # +1 for C_CAPTURE
            cmp_free = cmp_end
            if drain_en:
                drn_start = max(cmp_end, drn_free)
                drn_end = drn_start + (d_cyc - 1)  # C_CAPTURE already accounted
                drn_free = drn_end
                c_bank_free[c_bank_idx] = drn_end
                c_bank_idx ^= 1
        else:
            cmp_start = max(ldr_end, cmp_free)
            cmp_end = cmp_start + c_cyc + d_cyc
            cmp_free = cmp_end
            drn_free = cmp_end

        total_load += l_cyc
        total_compute += k_len + 2 * (cfg.n_arr - 1)
        total_drain += d_cyc
        if drain_en:
            bytes_drained += cfg.n_arr * cfg.n_arr * (1 if requant_en else 4)

    total_cycles = max(ldr_free, cmp_free, drn_free)
    total_possible_loads = 2 * len(tiles)
    reuse_factor = total_possible_loads / max(1, loads_executed)

    return GemmPerf(
        m=m,
        k=k,
        n=n,
        total_cycles=total_cycles,
        compute_cycles=total_compute,
        load_cycles=total_load,
        drain_cycles=total_drain,
        total_macs=m * k * n,
        bytes_loaded=bytes_loaded,
        bytes_drained=bytes_drained,
        reuse_factor=reuse_factor,
    )


def print_tier0_roofline_table() -> None:
    print("=== Tier 0-A Per-Tile Roofline (K=256, BW=8 B/cyc) ===")
    print(f"{'Config':<8} | {'Compute':>7} | {'A load':>6} | {'B load':>6} | {'Load tot':>8} | {'Bound'}")
    print("-" * 62)
    for n in (4, 8, 16):
        cfg = ArchConfig(n_arr=n, bw=8, max_k=256)
        comp = n and (256 + 2 * (n - 1))
        al = tile_a_load_cycles(cfg, 256)
        bl = tile_b_load_cycles(cfg, 256)
        lt = al + bl
        bound = "balanced" if lt <= comp else f"load-bound (idle ~{100*(lt-comp)/lt:.0f}%)"
        print(f"{n}x{n:<6} | {comp:>7} | {al:>6} | {bl:>6} | {lt:>8} | {bound}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Systolic array cycle & roofline model")
    parser.add_argument("--n", type=int, default=8)
    parser.add_argument("--bw", type=int, default=8)
    parser.add_argument("--gemm", nargs=3, type=int, default=[64, 256, 64], metavar=("M", "K", "N"))
    args = parser.parse_args()

    print_tier0_roofline_table()
    m, k, n = args.gemm
    print(f"\n=== GEMM ({m}x{k}x{n}) on {args.n}x{args.n}, BW={args.bw} ===")
    for three in (False, True):
        for order in ("naive", "a_stationary", "b_stationary"):
            cfg = ArchConfig(n_arr=args.n, bw=args.bw, max_k=256, three_engine=three)
            p = simulate_gemm(cfg, m, k, n, loop_order=order)
            print(
                f"3eng={str(three):<5} order={order:<12} -> "
                f"cyc={p.total_cycles:>6}, util={p.util_pct(args.n):5.1f}%, reuse={p.reuse_factor:.2f}x"
            )
