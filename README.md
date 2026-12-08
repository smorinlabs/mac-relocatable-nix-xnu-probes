# mac-relocatable-nix-xnu-probes

Empirical macOS/XNU probes evaluating the boundaries of Linux 7.3 BPF `binfmt_misc` and direct kernel `$ORIGIN` proposals on Apple Silicon (`arm64`).

Part of the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) experiment series.

## Inspiration

This repository tests the macOS/XNU feasibility of the two newest Linux kernel proposals from Farid Zakaria's 2026 relocatable-Nix work:

1. **Linux 7.3 BPF-backed `binfmt_misc` (`B` + `L` loader substitution + `T` transparent dispatch):**
   - Farid Zakaria's [*Linux kernel will support `$ORIGIN`, sort of*](https://fzakaria.com/2026/07/20/linux-kernel-will-support-origin-sort-of) (Jul 20, 2026)
   - Linux 7.3 documentation: [binfmt_misc — BPF-backed handlers](https://docs.kernel.org/admin-guide/binfmt-misc.html#bpf-backed-handlers)
   - [`NixOS/nixpkgs#587965`](https://github.com/NixOS/nixpkgs/pull/587965) — *nixos/binfmt: add relocatable executable support*
   - [LWN: Bringing BPF to binfmt_misc](https://lwn.net/Articles/1086947/)
2. **Direct kernel VFS `$ORIGIN` expansion in `PT_INTERP` and `#!` shebangs:**
   - Farid's [Jun 22, 2026 LKML RFC](https://lore.kernel.org/all/20260622043934.179879-1-farid.m.zakaria@gmail.com/)
   - Alan Urmancheev's [`alurm/relocatable-shebangs`](https://github.com/alurm/relocatable-shebangs) and [TacoSprint 2026 write-up](https://alurm.github.io/blog/2026-06-26-tacosprint.html) (which also highlighted XNU's `bsd/kern/kern_exec.c` ban on recursive `#!` scripts)

## Approach

Using a small C raw-`execve` harness (`src/raw_exec.c`, avoiding shell fallback so exact kernel `errno` and signal values are captured) and a Mach-O `LC_LOAD_DYLINKER` patcher (`scripts/patch_dylinker.py`), this repository empirically tests:

- **Probe 5A:** XNU `#!` expansion of `$ORIGIN`, `${ORIGIN}`, `@loader_path`, `@executable_path`, and CWD-relative paths.
- **Probe 5B:** XNU recursive `#!` behavior (`script2 -> #!script1 -> #!/bin/sh`).
- **Probe 5C:** XNU behavior when `LC_LOAD_DYLINKER` is pointed to `@loader_path/dyld` or an alternate path `/tmp/fake_dyld`.
- **Probe 5D & 5E:** Inspection of macOS kernel/OS surfaces (`binfmt_misc`, SIP via `csrutil`, Endpoint Security, `/etc/synthetic.conf`, unprivileged `chroot`).
- **Probe 5F & Real Nix Matrix:** Comparing stock `#!/nix/store/...`, Linux-7.3-style `#!$ORIGIN/...`, and a stock-XNU pure-text `#!/bin/sh` relative trampoline paired with `@loader_path`-relocated real Nix `bash` and `jq` closures under `sandbox-exec` denying `file-read*` and `process-exec*` on `/nix/store`.

## Running the Experiment

```bash
./run_all.sh
```

Or run each harness individually:

```bash
./synthetic/run_synthetic.sh   # Runs Probes 5A-5F with Xcode Command Line Tools only
./real-nix/run_real_nix.sh     # Runs the #! matrix against real copied Nix jq and bash closures
```

## Observed Results

Measured on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, SIP enabled, `Nix 2.31.6`):

| Probe / Test Case | Outcome | Observed Kernel Behavior |
|---|---|---|
| **5A:** `#!$ORIGIN/...`, `#!${ORIGIN}/...`, `#!@loader_path/...`, `#!@executable_path/...` | **BLOCKED** | Raw `execve()` fails with `errno=2 (No such file or directory)` for all four tokens. |
| **5A:** CWD-relative `#!../../pkg-a/bin/macho_interp` | **CWD-DEPENDENT** | Succeeds (`exited=0`) only when CWD matches the script's directory; fails with `errno=2 (ENOENT)` from any other directory. |
| **5B:** Recursive `#!` (`script2 -> script1 -> /bin/sh`) | **BLOCKED** | Single-level `#!` exits `0`; 2-level `#!` fails raw `execve()` with `errno=8 (Exec format error)` (`ENOEXEC`), confirming XNU `bsd/kern/kern_exec.c` forbids recursive shebangs (unlike Linux, which allows 5 levels). |
| **5C:** Alternate `LC_LOAD_DYLINKER` (`@loader_path/dyld` or `/tmp/fake_dyld`) | **BLOCKED** | Terminated immediately with `signaled=9 (Killed: 9)` — XNU hard-enforces `/usr/lib/dyld`. |
| **5D & 5E:** Kernel surfaces (`binfmt_misc`, SIP, `synthetic.conf`, `chroot`, Endpoint Security) | **HARD WALL** | No `/proc/sys/fs/binfmt_misc`, no eBPF exec hook, no unprivileged namespaces, SIP enabled, unprivileged `chroot` fails with `Operation not permitted`, `/etc/synthetic.conf` (`nix`) is system-wide/root-only, and Endpoint Security requires root + an Apple-granted entitlement and only observes/authorizes `exec` without rewriting interpreters. |
| **5F (Synthetic):** Pure-text `#!/bin/sh` relative trampoline | **PASS** (`exited=0`) | Runs from any CWD and survives moving the store (`mv store store-moved`). Recursive `#!` into the trampoline still fails with `errno=8 (ENOEXEC)`. |
| **Real Nix 1:** Stock `#!/nix/store/.../bin/bash` under `sandbox-exec` blocking `/nix/store` | **FAIL** | Raw `execve()` fails with `errno=1 (Operation not permitted)`. |
| **Real Nix 2:** Linux 7.3 style `#!$ORIGIN/.../bin/bash` on XNU | **FAIL** | Raw `execve()` fails with `errno=2 (No such file or directory)`. |
| **Real Nix 3:** `#!/bin/sh` trampoline -> `@loader_path` Nix `bash` -> `@loader_path` Nix `jq` under `sandbox-exec` | **PASS** (`exit=0`) | Printed `{"xnu_workaround":"sh-trampoline","bash":"5.3.3(1)-release"}` while all reads and execs on `/nix/store` were kernel-blocked. |

## Takeaways

- **Linux 7.3 BPF `binfmt_misc` and direct kernel `$ORIGIN` patches have no viable macOS equivalent** on stock SIP-enabled macOS: XNU is closed/SIP-protected, hard-enforces `/usr/lib/dyld`, has no `binfmt_misc` or eBPF exec hooks, and forbids recursive `#!`.
- **However, macOS only needs a kernel mechanism for `#!`—not for `PT_INTERP`:** Because `/usr/lib/dyld` and `/bin/sh` are fixed system paths guaranteed to exist on every Mac, combining [`mac-relocatable-nix-macho-rpath`](https://github.com/smorinlabs/mac-relocatable-nix-macho-rpath) (`@loader_path` for Mach-O binaries) with either a 2-line `#!/bin/sh` trampoline (pure text, breaks recursive `#!`) or a compiled Mach-O launcher from [`mac-relocatable-nix-launcher`](https://github.com/smorinlabs/mac-relocatable-nix-launcher) (supports recursive `#!`) solves binary + script relocation on stock macOS with zero kernel changes.
