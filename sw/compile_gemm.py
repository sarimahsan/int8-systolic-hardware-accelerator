"""Python software stack & compile_gemm() descriptor compiler (#30)."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import sys
import numpy as np

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from ref.int8_matmul_ref import int8_matmul_ref, requantize_int32_to_int8


@dataclass
class TileDescriptor:
    mt: int
    nt: int
    kc: int
    k_len: int
    m_rows: int
    n_cols: int
    acc_mode: int
    drain_en: int
    requant_en: int
    skip_load_a: int
    skip_load_b: int


def compile_gemm(
    m: int,
    k: int,
    n: int,
    n_arr: int = 4,
    max_k: int = 256,
    loop_order: str = "a_stationary",
    requant_en: bool = True,
) -> list[TileDescriptor]:
    """Compile an (M, K) x (K, N) GEMM into hardware-matched tile descriptors."""
    m_tiles = list(range(0, m, n_arr))
    n_tiles = list(range(0, n, n_arr))
    k_chunks = list(range(0, k, max_k))
    single_k = k <= max_k

    descs: list[TileDescriptor] = []
    if loop_order == "a_stationary":
        outer = [(mt, nt) for mt in m_tiles for nt in n_tiles]
    elif loop_order == "b_stationary":
        outer = [(mt, nt) for nt in n_tiles for mt in m_tiles]
    else:
        raise ValueError(f"Unsupported loop_order: {loop_order}")

    for mt, nt in outer:
        m_rows = min(n_arr, m - mt)
        n_cols = min(n_arr, n - nt)
        skip_a = int(loop_order == "a_stationary" and single_k and nt > 0)
        skip_b = int(loop_order == "b_stationary" and single_k and mt > 0)
        for kc in k_chunks:
            k_len = min(max_k, k - kc)
            last_k = int(kc + max_k >= k)
            descs.append(
                TileDescriptor(
                    mt=mt,
                    nt=nt,
                    kc=kc,
                    k_len=k_len,
                    m_rows=m_rows,
                    n_cols=n_cols,
                    acc_mode=int(kc > 0),
                    drain_en=last_k,
                    requant_en=int(requant_en and last_k == 1),
                    skip_load_a=skip_a,
                    skip_load_b=skip_b,
                )
            )
    return descs


def execute_compiled_gemm(
    a: np.ndarray,
    b: np.ndarray,
    descs: list[TileDescriptor],
    mul: int = 1,
    shift: int = 0,
    rnd_mode: int = 0,
) -> np.ndarray:
    """Execute compiled tile descriptors using the bit-exact reference model."""
    m, _ = a.shape
    _, n = b.shape
    out_dtype = np.int8 if any(d.requant_en for d in descs) else np.int32
    c_out = np.zeros((m, n), dtype=out_dtype)
    acc: dict[tuple[int, int], np.ndarray] = {}

    for d in descs:
        a_sub = a[d.mt : d.mt + d.m_rows, d.kc : d.kc + d.k_len]
        b_sub = b[d.kc : d.kc + d.k_len, d.nt : d.nt + d.n_cols]
        part = int8_matmul_ref(a_sub, b_sub)
        key = (d.mt, d.nt)
        acc[key] = (acc[key] + part) if d.acc_mode else part
        if d.drain_en:
            if d.requant_en:
                c_out[d.mt : d.mt + d.m_rows, d.nt : d.nt + d.n_cols] = requantize_int32_to_int8(
                    acc[key], mul, shift, rnd_mode=rnd_mode
                )
            else:
                c_out[d.mt : d.mt + d.m_rows, d.nt : d.nt + d.n_cols] = acc[key]
    return c_out


if __name__ == "__main__":
    rng = np.random.default_rng(42)
    a = rng.integers(-128, 128, size=(17, 70), dtype=np.int8)
    b = rng.integers(-128, 128, size=(70, 13), dtype=np.int8)
    descs = compile_gemm(17, 70, 13, n_arr=4, max_k=32, loop_order="a_stationary", requant_en=True)
    got = execute_compiled_gemm(a, b, descs, mul=123, shift=12, rnd_mode=2)
    exp = requantize_int32_to_int8(int8_matmul_ref(a, b), 123, 12, rnd_mode=2)
    assert np.array_equal(got, exp)
    print(f"compile_gemm() self-test passed ({len(descs)} descriptors).")
