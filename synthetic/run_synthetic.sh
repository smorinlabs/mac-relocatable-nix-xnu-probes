#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp5-synthetic.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

RAW_EXEC="$WORK/raw_exec"
clang -O2 -Wall -Wextra -o "$RAW_EXEC" "$ROOT/src/raw_exec.c"

echo "=== [Probe 5A] XNU #! token expansion (\$ORIGIN, \${ORIGIN}, @loader_path, @executable_path, CWD-relative) ==="
mkdir -p "$WORK/store/pkg-a/bin" "$WORK/store/pkg-b/bin" "$WORK/other-cwd"
cat > "$WORK/store/pkg-a/bin/interp" <<'EOF'
#!/bin/sh
echo "interp-ran: arg1=$1"
EOF
chmod +x "$WORK/store/pkg-a/bin/interp"

# Compile a real Mach-O binary interpreter so we don't hit Probe 5B (non-recursive shebangs)
clang -o "$WORK/store/pkg-a/bin/macho_interp" -x c - <<'EOF'
#include <stdio.h>
int main(int argc, char *argv[]) {
    printf("macho_interp_ran argc=%d script=%s\n", argc, argc > 1 ? argv[1] : "(none)");
    return 0;
}
EOF

for tok in '$ORIGIN' '${ORIGIN}' '@loader_path' '@executable_path'; do
  s="$WORK/store/pkg-b/bin/test_${tok//[^a-zA-Z]/}.sh"
  printf '#!%s/../../pkg-a/bin/macho_interp\n' "$tok" > "$s"
  chmod +x "$s"
  echo "--- token: $tok ---"
  set +e
  "$RAW_EXEC" "$s" 2>&1
  set -e
done

echo "--- CWD-relative shebang (#!../pkg-a/bin/macho_interp) ---"
s_rel="$WORK/store/pkg-b/bin/test_cwd_rel.sh"
printf '#!../../pkg-a/bin/macho_interp\n' > "$s_rel"
chmod +x "$s_rel"
echo "  from matching CWD ($WORK/store/pkg-b/bin):"
(cd "$WORK/store/pkg-b/bin" && "$RAW_EXEC" "$s_rel") || true
echo "  from unrelated CWD ($WORK/other-cwd):"
set +e
(cd "$WORK/other-cwd" && "$RAW_EXEC" "$s_rel") 2>&1
set -e

echo ""
echo "=== [Probe 5B] XNU recursive #! shebangs (script2 -> #!script1 -> #!/bin/sh) via raw execve() ==="
s_outer="$WORK/store/pkg-b/bin/outer.sh"
printf '#!%s\n' "$WORK/store/pkg-a/bin/interp" > "$s_outer"
chmod +x "$s_outer"
echo "  direct exec of script1 (1 level, expect PASS):"
"$RAW_EXEC" "$WORK/store/pkg-a/bin/interp"
echo "  direct exec of script2 -> script1 (2 levels, expect XNU ENOEXEC errno=8):"
set +e
"$RAW_EXEC" "$s_outer" 2>&1
set -e

echo ""
echo "=== [Probe 5C] Alternate LC_LOAD_DYLINKER paths (Mach-O PT_INTERP analog) ==="
clang -o "$WORK/hello_dyld_origin" -x c - <<'EOF'
#include <stdio.h>
int main(void) { puts("hello"); return 0; }
EOF
cp "$WORK/hello_dyld_origin" "$WORK/hello_dyld_tmp"
python3 "$ROOT/scripts/patch_dylinker.py" "$WORK/hello_dyld_origin" "@loader_path/dyld"
python3 "$ROOT/scripts/patch_dylinker.py" "$WORK/hello_dyld_tmp" "/tmp/fake_dyld"
echo "  exec with LC_LOAD_DYLINKER=@loader_path/dyld:"
set +e
"$RAW_EXEC" "$WORK/hello_dyld_origin" 2>&1
echo "  exec with LC_LOAD_DYLINKER=/tmp/fake_dyld:"
"$RAW_EXEC" "$WORK/hello_dyld_tmp" 2>&1
set -e

echo ""
echo "=== [Probe 5D & 5E] macOS kernel/OS surface inspection (binfmt_misc, SIP, synthetic.conf, Endpoint Security) ==="
echo "  uname: $(uname -srm)"
echo "  sw_vers: $(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "  /proc/sys/fs/binfmt_misc exists: $([[ -e /proc/sys/fs/binfmt_misc ]] && echo yes || echo no)"
echo "  csrutil status: $(csrutil status 2>&1)"
echo "  EndpointSecurity SDK header present: $([[ -e "$(xcrun --show-sdk-path)/usr/include/EndpointSecurity/EndpointSecurity.h" ]] && echo yes || echo no) (runtime in dyld shared cache; requires root + Apple entitlement; observe/auth only, no PT_INTERP/shebang rewrite)"
echo "  /etc/synthetic.conf:"
if [[ -f /etc/synthetic.conf ]]; then
  sed 's/^/    /' /etc/synthetic.conf
else
  echo "    (not present)"
fi
echo "  unprivileged chroot check (expect EPERM):"
set +e
/usr/sbin/chroot "$WORK" /bin/echo hi 2>&1
echo "  chroot_exit=$?"
set -e

echo ""
echo "=== [Probe 5F] Stock-XNU pure-text workaround: #!/bin/sh relative trampoline ==="
cat > "$WORK/store/pkg-b/bin/reloc_trampoline.sh" <<'EOF'
#!/bin/sh
SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SELF_DIR/../../pkg-a/bin/macho_interp" "$0" "$@"
EOF
chmod +x "$WORK/store/pkg-b/bin/reloc_trampoline.sh"
echo "  from unrelated CWD ($WORK/other-cwd):"
(cd "$WORK/other-cwd" && "$RAW_EXEC" "$WORK/store/pkg-b/bin/reloc_trampoline.sh")
echo "  move store and re-run from unrelated CWD:"
mv "$WORK/store" "$WORK/store-moved"
(cd "$WORK/other-cwd" && "$RAW_EXEC" "$WORK/store-moved/pkg-b/bin/reloc_trampoline.sh")
echo "  caveat: recursive #! pointing at the #!/bin/sh trampoline still fails XNU raw execve (expect ENOEXEC):"
printf '#!%s\n' "$WORK/store-moved/pkg-b/bin/reloc_trampoline.sh" > "$WORK/store-moved/pkg-b/bin/caller.sh"
chmod +x "$WORK/store-moved/pkg-b/bin/caller.sh"
set +e
"$RAW_EXEC" "$WORK/store-moved/pkg-b/bin/caller.sh" 2>&1
set -e
