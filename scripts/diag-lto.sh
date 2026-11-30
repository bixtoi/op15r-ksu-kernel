#!/usr/bin/env bash
# Read-only LTO / KMI / Rust / ashmem diagnostics. Never fails the build.
set -uo pipefail
: "${KROOT:?}"
cd "$KROOT"
sec() { printf '\n######## %s\n' "$*"; }

sec "final .config: RUST / BTF / LTO / ashmem / binder"
CFG=$(find bazel-bin/common -name .config -path '*kernel_aarch64*' 2>/dev/null | head -1)
echo "cfg=$CFG"
grep -E '^(# )?CONFIG_(RUST|DEBUG_INFO_BTF|LTO_[A-Z_]+|CFI_CLANG|ASHMEM|ANDROID_BINDER_IPC[A-Z_]*|DEFAULT_TCP_CONG)[= ]' "$CFG" || true
exit 0
