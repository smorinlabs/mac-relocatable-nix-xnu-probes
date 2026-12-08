#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
chmod +x "$ROOT/synthetic/run_synthetic.sh" "$ROOT/real-nix/run_real_nix.sh" "$ROOT/scripts/patch_dylinker.py"

echo "========================================"
echo "EXPERIMENT 5: XNU KERNEL & EXEC PROBES"
echo "========================================"
"$ROOT/synthetic/run_synthetic.sh"

echo ""
echo "========================================"
echo "EXPERIMENT 5: REAL /nix/store SHEBANG MATRIX"
echo "========================================"
"$ROOT/real-nix/run_real_nix.sh"
