#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp5-real-nix.XXXXXX)"
trap 'chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

RAW_EXEC="$WORK/raw_exec"
clang -O2 -Wall -Wextra -o "$RAW_EXEC" "$ROOT/src/raw_exec.c"

JQ_BIN="${JQ_BIN:-$(ls -d /nix/store/*-jq-*-bin | head -n 1)}"
BASH_PKG="${BASH_PKG:-$(for d in /nix/store/*-bash-interactive-*; do [[ -x "$d/bin/bash" ]] && { echo "$d"; break; }; done)}"
SANDBOX_PROFILE='(version 1)(allow default)(deny file-read* (subpath "/nix/store"))(deny process-exec* (subpath "/nix/store"))'

RELOC_STORE="$WORK/moved/nix/store"
mkdir -p "$RELOC_STORE"

for p in $(nix-store -qR "$JQ_BIN" "$BASH_PKG"); do
  base="$(basename "$p")"
  [[ ! -e "$RELOC_STORE/$base" ]] && cp -R "$p" "$RELOC_STORE/$base"
done
chmod -R u+w "$RELOC_STORE"

# Relocate Mach-O dylibs with @loader_path so the binary layer is location-independent
python3 - "$RELOC_STORE" <<'EOF'
import os, stat, subprocess, sys
from pathlib import Path
MAGICS = {b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe"}
store = Path(sys.argv[1]).resolve()
prefix = "/nix/store/"
for r, _, files in os.walk(store):
    for fn in sorted(files):
        p = Path(r) / fn
        if p.is_symlink() or not p.is_file(): continue
        if p.open("rb").read(4) not in MAGICS: continue
        id_lines = [l.strip() for l in subprocess.check_output(["otool", "-D", str(p)], text=True).splitlines()[1:] if l.strip()]
        iid = id_lines[0] if id_lines else None
        deps = [l.strip().split(" (", 1)[0] for l in subprocess.check_output(["otool", "-L", str(p)], text=True).splitlines()[1:]]
        args = []
        rel_dir = p.relative_to(store).parent
        if iid and iid.startswith(prefix):
            args += ["-id", f"@loader_path/{p.name}"]
        for d in deps:
            if d and d != iid and d.startswith(prefix):
                args += ["-change", d, f"@loader_path/{os.path.relpath(Path(d[len(prefix):]), rel_dir)}"]
        if args:
            m = p.stat().st_mode
            p.chmod(m | stat.S_IWUSR)
            subprocess.run(["install_name_tool", *args, str(p)], check=True, capture_output=True)
            subprocess.run(["codesign", "--force", "--sign", "-", str(p)], check=True, capture_output=True)
            p.chmod(m)
EOF

JQ_BASE="$(basename "$JQ_BIN")"
BASH_BASE="$(basename "$BASH_PKG")"
SCR_DIR="$RELOC_STORE/dddddddddddddddddddddddddddddddd-probe-scripts/bin"
mkdir -p "$SCR_DIR"

# 1. Stock Nix shebang
cat > "$SCR_DIR/1-nix-abs.sh" <<EOF
#!$BASH_PKG/bin/bash
echo "ran"
EOF

# 2. Linux 7.3 / $ORIGIN-style shebang
cat > "$SCR_DIR/2-origin.sh" <<EOF
#!\$ORIGIN/../../$BASH_BASE/bin/bash
echo "ran"
EOF

# 3. Stock-XNU pure-text #!/bin/sh relative trampoline calling relocated Nix bash + jq
cat > "$SCR_DIR/3-sh-trampoline.sh" <<EOF
#!/bin/sh
SELF_DIR="\$(CDPATH= cd -- "\$(dirname -- "\$0")" && pwd)"
exec "\$SELF_DIR/../../$BASH_BASE/bin/bash" "\$SELF_DIR/.3-sh-trampoline.sh.real" "\$@"
EOF
cat > "$SCR_DIR/.3-sh-trampoline.sh.real" <<EOF
set -euo pipefail
SELF_DIR="\$(cd "\$(dirname "\$0")" && pwd)"
echo '{"xnu_workaround":"sh-trampoline","bash":"'"\$BASH_VERSION"'"}' | "\$SELF_DIR/../../$JQ_BASE/bin/jq" -c .
EOF

chmod +x "$SCR_DIR"/1-nix-abs.sh "$SCR_DIR"/2-origin.sh "$SCR_DIR"/3-sh-trampoline.sh

echo "=== [Real Nix 1] Raw #!/nix/store/.../bin/bash under sandbox blocking /nix/store (expect FAIL EPERM) ==="
set +e
sandbox-exec -p "$SANDBOX_PROFILE" "$RAW_EXEC" "$SCR_DIR/1-nix-abs.sh" 2>&1
set -e

echo ""
echo "=== [Real Nix 2] Linux 7.3 style #!\$ORIGIN/.../bin/bash on XNU (expect FAIL ENOENT) ==="
set +e
sandbox-exec -p "$SANDBOX_PROFILE" "$RAW_EXEC" "$SCR_DIR/2-origin.sh" 2>&1
set -e

echo ""
echo "=== [Real Nix 3] #!/bin/sh relative trampoline -> @loader_path Nix bash -> @loader_path Nix jq under sandbox blocking /nix/store (expect PASS) ==="
OUT=$(sandbox-exec -p "$SANDBOX_PROFILE" "$SCR_DIR/3-sh-trampoline.sh")
echo "trampoline_output=$OUT"
echo "$OUT" | grep -q '"xnu_workaround":"sh-trampoline"'
