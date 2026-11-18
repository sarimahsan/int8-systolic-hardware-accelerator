"""Bit-exact INT8 matmul reference and test-vector generator.

Matches the RTL spec in docs/spec.md:
- Signed INT8 inputs A [M, K] and B [K, N]
- Signed INT32 accumulation (exact two's-complement arithmetic)
- Optional fixed-point requantization to INT8 (for Week 4)
"""

from __future__ import annotations

import argparse
from pathlib import Path
import numpy as np

try:
    import torch
    HAS_TORCH = True
except ImportError:
    HAS_TORCH = False


def int8_matmul_ref(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    """Compute exact INT32 matrix product of two INT8 arrays.

    Args:
        a: int8 array of shape (M, K)
        b: int8 array of shape (K, N)

    Returns:
        int32 array of shape (M, N)
    """
    if a.dtype != np.int8 or b.dtype != np.int8:
        raise ValueError(f"Expected int8 inputs, got {a.dtype} and {b.dtype}")
    if a.ndim != 2 or b.ndim != 2 or a.shape[1] != b.shape[0]:
        raise ValueError(f"Incompatible shapes {a.shape} and {b.shape}")

    # Promote to int32 before multiply-accumulate so intermediate sums match RTL.
    return np.matmul(a.astype(np.int32), b.astype(np.int32), dtype=np.int32)


def requantize_int32_to_int8(
    c: np.ndarray,
    mul: int,
    shift: int,
    rnd_mode: int = 0,
) -> np.ndarray:
    """Fixed-point requantization: round((c * mul) >> shift) clamped to [-128, 127].

    rnd_mode:
      0: half-up (round toward +inf on ties)
      1: half-away-from-zero (symmetric)
      2: half-even (round-to-nearest-even)
    """
    if c.dtype != np.int32:
        raise ValueError(f"Expected int32 input, got {c.dtype}")
    if shift < 0:
        raise ValueError(f"shift must be >= 0, got {shift}")

    eff_shift = min(int(shift), 47)
    prod = c.astype(np.int64) * int(mul)
    if eff_shift > 0:
        half = 1 << (eff_shift - 1)
        if rnd_mode == 0:
            prod = (prod + half) >> eff_shift
        elif rnd_mode == 1:
            rc = np.where(prod < 0, half - 1, half)
            prod = (prod + rc) >> eff_shift
        elif rnd_mode == 2:
            tie_bit = (prod >> eff_shift) & 1
            prod = (prod + (half - 1) + tie_bit) >> eff_shift
        else:
            raise ValueError(f"Unsupported rnd_mode {rnd_mode}")
    return np.clip(prod, -128, 127).astype(np.int8)


def generate_edge_cases(size: int = 4) -> list[tuple[str, np.ndarray, np.ndarray]]:
    """Return deterministic edge-case (name, A, B) pairs for RTL verification."""
    zeros = np.zeros((size, size), dtype=np.int8)
    ones = np.ones((size, size), dtype=np.int8)
    min_val = np.full((size, size), -128, dtype=np.int8)
    max_val = np.full((size, size), 127, dtype=np.int8)
    eye = np.eye(size, dtype=np.int8)

    return [
        ("zeros", zeros, zeros),
        ("identity", np.arange(size * size, dtype=np.int8).reshape(size, size), eye),
        ("min_x_min", min_val, min_val),   # (-128)*(-128)*K -> tests positive peak
        ("min_x_max", min_val, max_val),   # (-128)*(127)*K  -> tests negative peak
        ("max_x_max", max_val, max_val),
        ("ones", ones, ones),
    ]


def save_hex_vectors(out_dir: Path, name: str, a: np.ndarray, b: np.ndarray, c: np.ndarray) -> None:
    """Write two's-complement hex files (one element per line) for Verilog $readmemh."""
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / f"{name}_a.hex").write_text(
        "\n".join(f"{int(v) & 0xFF:02x}" for v in a.ravel()) + "\n"
    )
    (out_dir / f"{name}_b.hex").write_text(
        "\n".join(f"{int(v) & 0xFF:02x}" for v in b.ravel()) + "\n"
    )
    (out_dir / f"{name}_c.hex").write_text(
        "\n".join(f"{int(v) & 0xFFFFFFFF:08x}" for v in c.ravel()) + "\n"
    )


def run_self_test() -> None:
    rng = np.random.default_rng(42)

    for name, a, b in generate_edge_cases(size=4):
        c_np = int8_matmul_ref(a, b)
        assert c_np.dtype == np.int32
        if HAS_TORCH:
            c_pt = torch.matmul(
                torch.from_numpy(a).to(torch.int32),
                torch.from_numpy(b).to(torch.int32),
            ).numpy()
            assert np.array_equal(c_np, c_pt), f"Mismatch on {name}"

    for shape in [(4, 4, 4), (1, 896, 896), (4, 896, 896)]:
        m, k, n = shape
        a = rng.integers(-128, 128, size=(m, k), dtype=np.int8)
        b = rng.integers(-128, 128, size=(k, n), dtype=np.int8)
        c_np = int8_matmul_ref(a, b)
        if HAS_TORCH:
            c_pt = torch.matmul(
                torch.from_numpy(a).to(torch.int32),
                torch.from_numpy(b).to(torch.int32),
            ).numpy()
            assert np.array_equal(c_np, c_pt), f"Mismatch on shape {shape}"

    print(f"Self-test passed (PyTorch cross-check: {'enabled' if HAS_TORCH else 'skipped'}).")


def main() -> None:
    parser = argparse.ArgumentParser(description="INT8 matmul reference and vector generator")
    parser.add_argument("--emit-vectors", type=Path, default=None, help="Directory to write .hex test vectors")
    args = parser.parse_args()

    run_self_test()

    if args.emit_vectors is not None:
        for name, a, b in generate_edge_cases(size=4):
            c = int8_matmul_ref(a, b)
            save_hex_vectors(args.emit_vectors, name, a, b, c)
        print(f"Wrote 4x4 edge-case vectors to {args.emit_vectors}")


if __name__ == "__main__":
    main()
