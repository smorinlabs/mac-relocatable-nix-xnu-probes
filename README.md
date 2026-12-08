# mac-relocatable-nix-xnu-probes

**Outcome:** Neither Linux 7.3 BPF-backed `binfmt_misc` nor direct kernel `$ORIGIN` expansion has a viable kernel equivalent on stock SIP-enabled macOS (`arm64`). Raw `execve()` probes confirm that XNU (the macOS kernel) rejects `$ORIGIN` and `@loader_path` in `#!` lines (`ENOENT`, `errno=2`), forbids recursive `#!` shebangs (`ENOEXEC`, `errno=8`), kills binaries that change `LC_LOAD_DYLINKER` (`SIGKILL`), and exposes no `binfmt_misc`, eBPF exec hook, or unprivileged mount namespaces. However, because macOS guarantees `/usr/lib/dyld` and `/bin/sh` at fixed system paths, pairing Experiment 1's `@loader_path` Mach-O relocation with a two-line pure-text `#!/bin/sh` relative trampoline relocates real Nix `bash` and `jq` scripts on stock macOS with zero kernel changes.

This repository is Experiment 5 of five in the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) series, which tests whether Linux relocatable-Nix strategies work on macOS.

## Inspiration and Context

This repository tests the macOS feasibility of the two newest Linux kernel mechanisms from Farid Zakaria's 2026 relocatable-Nix work:

1. **Linux 7.3 BPF-backed `binfmt_misc` (`B` handler type, `L` loader substitution, and `T` transparent dispatch):**
   - [*Linux kernel will support `$ORIGIN`, sort of*](https://fzakaria.com/2026/07/20/linux-kernel-will-support-origin-sort-of) (July 20, 2026), Farid Zakaria's walkthrough of his collaboration with Linux VFS maintainer Christian Brauner.
   - [Linux kernel `binfmt_misc` documentation (BPF-backed handlers)](https://docs.kernel.org/admin-guide/binfmt-misc.html#bpf-backed-handlers).
   - [`NixOS/nixpkgs#587965`](https://github.com/NixOS/nixpkgs/pull/587965), Farid Zakaria's NixOS module pull request adding `boot.binfmt.relocatable.enable`.
   - [LWN: *Bringing BPF to binfmt_misc*](https://lwn.net/Articles/1086947/).
2. **Direct kernel VFS `$ORIGIN` expansion in `PT_INTERP` and `#!` shebangs:**
   - Farid Zakaria's [June 22, 2026 LKML RFC](https://lore.kernel.org/all/20260622043934.179879-1-farid.m.zakaria@gmail.com/) proposing `$ORIGIN` inside ELF `PT_INTERP`.
   - Alan Urmancheev's [`alurm/relocatable-shebangs`](https://github.com/alurm/relocatable-shebangs) and [TacoSprint 2026 write-up](https://alurm.github.io/blog/2026-06-26-tacosprint.html), which also highlighted XNU's prohibition on recursive `#!` scripts in `bsd/kern/kern_exec.c`.

## How the Experiment Works

Shells such as `bash` and `/bin/sh` often fall back to executing a script themselves when `execve()` returns `ENOEXEC`, hiding the real kernel error. To capture exact XNU kernel `errno` and signal values without shell fallback, `src/raw_exec.c` invokes `execve()` directly in a child process and prints the raw failure code. `scripts/patch_dylinker.py` edits `LC_LOAD_DYLINKER` (the Mach-O dynamic linker header) and ad-hoc re-signs test binaries.

The harnesses run six probes:

- **Probe 5A:** Raw `execve()` on scripts whose `#!` lines use `$ORIGIN`, `${ORIGIN}`, `@loader_path`, `@executable_path`, or a bare relative path (`#!../../pkg-a/bin/macho_interp`) from both matching and unrelated working directories.
- **Probe 5B:** Raw `execve()` on a one-level `#!` script versus a two-level recursive `#!` script (`outer.sh` -> `#!interp` -> `#!/bin/sh`).
- **Probe 5C:** Raw `execve()` on Mach-O executables whose `LC_LOAD_DYLINKER` was patched to `@loader_path/dyld` or `/tmp/fake_dyld`.
- **Probe 5D and 5E:** Read-only inspection of macOS OS surfaces: `/proc/sys/fs/binfmt_misc`, System Integrity Protection (`csrutil status`), Endpoint Security SDK headers, `/etc/synthetic.conf` (the root-configured APFS synthetic root file Nix uses to create `/nix`), and unprivileged `/usr/sbin/chroot`.
- **Probe 5F and Real Nix Matrix:** Comparing stock `#!/nix/store/.../bin/bash`, Linux-7.3-style `#!$ORIGIN/.../bin/bash`, and a two-line pure-text `#!/bin/sh` relative trampoline pointing into `@loader_path`-relocated real Nix `bash` and `jq` closures under `sandbox-exec` (the macOS Seatbelt sandbox CLI) blocking both `file-read*` and `process-exec*` on `/nix/store`.

The snippet below shows the exact two-line `#!/bin/sh` trampoline tested in Probe 5F and Real Nix 3.

```sh
#!/bin/sh
SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SELF_DIR/../../<hash>-bash-interactive/bin/bash" "$SELF_DIR/.script.real" "$@"
```

Reading: because `/bin/sh` is guaranteed to exist at a fixed system path on every macOS host, this trampoline resolves the store-relative Nix interpreter from any working directory and across arbitrary store moves with no compiled launcher binary.

## Prerequisites and Verification

- **XNU kernel probes (`synthetic/run_synthetic.sh`):** Requires only macOS Xcode Command Line Tools (`clang`, `codesign`, `xcrun`, and `python3`). Read-only against host configuration (`/etc/synthetic.conf` is inspected, never modified).
- **Real Nix `#!` matrix (`real-nix/run_real_nix.sh`):** Additionally requires Nix and existing `jq` and `bash-interactive` packages in `/nix/store`.

Run both harnesses with one command, or run either harness individually:

```bash
./run_all.sh
./synthetic/run_synthetic.sh
./real-nix/run_real_nix.sh
```

How success is observed: the command exits with status `0`, Probes 5A through 5C reproduce XNU's exact kernel rejections (`errno=2`, `errno=8`, and `signaled=9`), and Real Nix 3 prints `{"xnu_workaround":"sh-trampoline","bash":"5.3.3(1)-release"}` while Seatbelt blocks all reads and execs on `/nix/store`.

## Observed Results

All measurements below were observed on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, System Integrity Protection enabled, `Nix 2.31.6`). The table summarizes which kernel capabilities exist or are blocked on stock macOS.

| Probe or test case | Expected on Linux 7.3 (with BPF handler) | Observed on macOS 27.2.1 (XNU) | Key evidence |
|---|---|---|---|
| **5A:** `#!$ORIGIN/...`, `#!${ORIGIN}/...`, `#!@loader_path/...`, `#!@executable_path/...` | Pass (`$ORIGIN` via BPF `script_origin`) | Blocked (`ENOENT`) | Raw `execve()` failed with `errno=2 (No such file or directory)` for all four tokens. |
| **5A:** Bare relative `#!../../pkg-a/bin/macho_interp` | CWD-dependent | CWD-dependent | Exited `0` when CWD matched the script directory; failed with `errno=2 (No such file or directory)` from another CWD. |
| **5B:** Recursive `#!` (`outer.sh` -> `#!interp` -> `#!/bin/sh`) | Pass (Linux allows 5 levels) | Blocked (`ENOEXEC`) | Single-level `#!` exited `0`; two-level `#!` failed raw `execve()` with `errno=8 (Exec format error)`. |
| **5C:** Alternate `LC_LOAD_DYLINKER` (`@loader_path/dyld` or `/tmp/fake_dyld`) | Pass (`PT_INTERP` via BPF `L` flag) | Blocked (`SIGKILL`) | Both terminated with `signaled=9 (Killed: 9)` because XNU enforces `/usr/lib/dyld`. |
| **5D and 5E:** Kernel surfaces (`binfmt_misc`, SIP, `synthetic.conf`, `chroot`, Endpoint Security) | `binfmt_misc` + unprivileged userns exist | Hard wall | No `/proc/sys/fs/binfmt_misc`; SIP enabled; unprivileged `chroot` failed with `Operation not permitted`; `/etc/synthetic.conf` contains `nix` (system-wide, root-only); Endpoint Security requires root and an Apple-granted entitlement and only observes or authorizes `exec` without rewriting interpreters. |
| **5F (Synthetic):** Pure-text `#!/bin/sh` relative trampoline | Works | Pass (`exit=0`) | Ran from an unrelated CWD and survived moving the store (`mv store store-moved`). Recursive `#!` into the trampoline still failed with `errno=8 (Exec format error)`. |
| **Real Nix 1:** Stock `#!/nix/store/.../bin/bash` under `sandbox-exec` blocking `/nix/store` | Fails without store | Fail (`EPERM`) | Raw `execve()` failed with `errno=1 (Operation not permitted)`. |
| **Real Nix 2:** Linux-7.3-style `#!$ORIGIN/.../bin/bash` under `sandbox-exec` | Pass with BPF handler | Fail (`ENOENT`) | Raw `execve()` failed with `errno=2 (No such file or directory)`. |
| **Real Nix 3:** `#!/bin/sh` trampoline invoking `@loader_path` Nix `bash` and `jq` under `sandbox-exec` | Works | Pass (`exit=0`) | Printed `{"xnu_workaround":"sh-trampoline","bash":"5.3.3(1)-release"}` while all reads and execs on `/nix/store` were blocked. |

Reading: XNU blocks every kernel-level exec-hook path used by Linux 7.3, but macOS only needs a workaround for `#!` scripts because `/usr/lib/dyld` is already location-independent.

## Limits and Trade-Offs

- **No recursive `#!` on `#!/bin/sh` trampolines:** If another script uses `#!/path/to/trampoline` as its interpreter, XNU fails with `errno=8 (Exec format error)`. When recursive `#!` support is required, use the compiled Mach-O launcher in [`smorinlabs/mac-relocatable-nix-launcher`](https://github.com/smorinlabs/mac-relocatable-nix-launcher) (`--scripts-only --no-lib-farm`) instead.
- **SIP-disabled / custom-XNU hosts not tested:** All probes ran on stock macOS with SIP enabled (`csrutil status: enabled`), representing the realistic environment for macOS developers and CI/remote-build workers.
