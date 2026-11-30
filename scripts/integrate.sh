#!/usr/bin/env bash
# Apply every source-level change to $KROOT/common for official tiann/KernelSU + ThinLTO.
# Strict: every pin is SHA-verified, every anchor is asserted, and any reject is fatal.
#
#   KROOT  workspace holding the repo-synced kernel tree ($KROOT/common is kernel/common)
#   WORK   scratch directory for the pinned upstream clones
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
source "$HERE/pins.env"
source "$HERE/scripts/lib.sh"
: "${KROOT:?}" "${WORK:?}"
K="$KROOT/common"
[ -d "$K/fs" ] || die "no kernel tree at $K"
mkdir -p "$WORK"
cd "$K"

# --------------------------------------------------------------------------------------------------------
say "1/12 fetch pinned upstreams"
clone_at "$KSU_REPO"           "$KROOT/KernelSU"        "$KSU_PIN" full
clone_at "$SUSFS_REPO"         "$WORK/susfs4ksu"        "$SUSFS_PIN"
clone_at "$REKERNEL_REPO"      "$WORK/Re-Kernel"        "$REKERNEL_PIN"
clone_at "$WILD_PATCHES_REPO"  "$WORK/wild-patches"     "$WILD_PATCHES_PIN"
clone_at "$WILD_GKI_REPO"      "$WORK/wild-gki"         "$WILD_GKI_PIN"
WILD_SCRIPTS="$WORK/wild-gki/.github/scripts"
WP="$WORK/wild-patches/common"

# --------------------------------------------------------------------------------------------------------
say "2/12 Official tiann/KernelSU (built-in @ ${KSU_PIN:0:8})"
KSU="$KROOT/KernelSU"
[ -f "$KSU/kernel/Kbuild" ] || die "KernelSU checkout missing kernel/Kbuild"

# Compute deterministic KSU_VERSION hermetically so Kleaf sandbox doesn't fall back to 16
KSU_BASE="$(git -C "$KSU" merge-base HEAD origin/main 2>/dev/null || git -C "$KSU" rev-parse HEAD)"
KSU_COUNT="$(git -C "$KSU" rev-list --count "$KSU_BASE")"
KSU_VER=$((30000 + KSU_COUNT))
echo "Official KernelSU version: $KSU_VER (commit ${KSU_PIN:0:8}, base count $KSU_COUNT)"

python3 - "$KSU/kernel/Kbuild" "$KSU_VER" <<'PY'
import re, sys
p, ver = sys.argv[1], sys.argv[2]
s = open(p, encoding="utf-8").read()
# Pin KSU_VERSION directly so hermetic Kleaf builds without .git always get the exact version
s, n = re.subn(
    r'ifdef KSU_GIT_VERSION_VALID.*?endif',
    f'KSU_VERSION := {ver}\n$(info -- KernelSU version (pinned): $(KSU_VERSION))\nccflags-y += -DKSU_VERSION=$(KSU_VERSION)',
    s, count=1, flags=re.S
)
if n != 1:
    sys.exit(f"KernelSU Kbuild KSU_VERSION anchor moved (matches={n})")
open(p, "w", encoding="utf-8").write(s)
print(f"KernelSU Kbuild pinned to KSU_VERSION={ver}")
PY

grep -E '^KSU_PACKAGE_NAME|^KSU_EXPECTED_(SIZE|HASH)' "$KSU/kernel/Kbuild"

[ -e drivers/kernelsu ] && die "drivers/kernelsu already exists"
ln -s "$(realpath --relative-to=drivers "$KSU/kernel")" drivers/kernelsu
printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
[ "$(grep -c '^endmenu' drivers/Kconfig)" = 1 ] || die "drivers/Kconfig does not have exactly one endmenu"
sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || die "Kconfig hook not inserted"

# --------------------------------------------------------------------------------------------------------
say "3/12 SUSFS for official tiann/KernelSU (gki-android16-6.12 @ ${SUSFS_PIN:0:8})"
# 3a. KernelSU-side 10_enable_susfs_for_ksu.patch (prefer WildKernels vendored copy if it dry-runs clean)
UPSTREAM_KSU_PATCH="$WORK/susfs4ksu/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch"
VENDORED_KSU_PATCH="$WORK/wild-gki/.github/patches/susfs-ksu/10_enable_susfs_for_ksu.patch"
KSU_SUSFS_PATCH="$UPSTREAM_KSU_PATCH"
[ -f "$UPSTREAM_KSU_PATCH" ] || die "missing $UPSTREAM_KSU_PATCH"
if [ -f "$VENDORED_KSU_PATCH" ] && (cd "$KSU" && patch -p1 --dry-run --forward < "$VENDORED_KSU_PATCH" >/dev/null 2>&1); then
  KSU_SUSFS_PATCH="$VENDORED_KSU_PATCH"
  echo "[*] using WildKernels vendored 10_enable_susfs_for_ksu.patch"
else
  echo "[*] using upstream susfs4ksu 10_enable_susfs_for_ksu.patch"
fi
(cd "$KSU" && apply_patch "$KSU_SUSFS_PATCH")

# Fix selinux_hide.c -Wpointer-bool-conversion / static linkage on 6.6+ after 10_enable_susfs_for_ksu.patch
while IFS= read -r -d '' f; do
  if grep -q "extern void security_dump_masked_av_fn" "$f"; then
    echo "[*] patching $f (extern-function form)"
    sed -i 's/if (security_dump_masked_av_fn)/if (\&security_dump_masked_av_fn)/g' "$f"
    sed -i 's/if (security_dump_masked_av_fn != NULL)/if (\&security_dump_masked_av_fn != NULL)/g' "$f"
    sed -i 's/if (context_struct_compute_av_fn)/if (\&context_struct_compute_av_fn)/g' "$f"
    sed -i 's/if (context_struct_compute_av_fn != NULL)/if (\&context_struct_compute_av_fn != NULL)/g' "$f"
  elif grep -q "if (security_dump_masked_av_fn)" "$f"; then
    echo "[*] patching $f (pointer form)"
    sed -i 's/if (security_dump_masked_av_fn)/if (security_dump_masked_av_fn != NULL)/g' "$f"
    sed -i 's/if (context_struct_compute_av_fn)/if (context_struct_compute_av_fn != NULL)/g' "$f"
  fi
  if grep -q "^static int security_context_to_sid_with_policy" "$f"; then
    sed -i 's/^static int security_context_to_sid_with_policy/int security_context_to_sid_with_policy/g' "$f"
    sed -i 's/^static int security_sid_to_context_with_policy/int security_sid_to_context_with_policy/g' "$f"
    sed -i 's/^static void security_compute_av_user_with_policy/void security_compute_av_user_with_policy/g' "$f"
    sed -i 's/^static void __nocfi security_compute_av_user_with_policy/void __nocfi security_compute_av_user_with_policy/g' "$f"
  fi
done < <(find "$KSU" -name selinux_hide.c -not -path '*/.git/*' -print0)

# 3b. Core kernel SUSFS files and 50_add_susfs_in_gki-android16-6.12.patch
PATCH=50_add_susfs_in_gki-android16-6.12.patch
cp "$WORK/susfs4ksu/kernel_patches/fs/"*             fs/
cp "$WORK/susfs4ksu/kernel_patches/include/linux/"*  include/linux/
cp "$WORK/susfs4ksu/kernel_patches/$PATCH" .
python3 - fs/susfs.c <<'PYEOF'
import sys
p = sys.argv[1]; s = open(p, encoding='utf-8').read()
if 'SUSFS_LOGI_RL' in s and '#ifndef SUSFS_LOGI_RL' not in s:
    stub = """#ifndef SUSFS_LOGI_RL
#define SUSFS_LOGI_RL(fmt, ...)
#endif
#ifndef SUSFS_LOGE_RL
#define SUSFS_LOGE_RL(fmt, ...)
#endif

"""
    i = s.find('/* selinux hide */')
    if i < 0: i = s.find('static DEFINE_MUTEX(')
    if i < 0: sys.exit('fs/susfs.c: no anchor for SUSFS_LOG*_RL stubs')
    open(p, 'w', encoding='utf-8').write(s[:i] + stub + s[i:])
    print('added SUSFS_LOGI_RL/LOGE_RL stubs')
PYEOF
python3 "$WILD_SCRIPTS/susfs_guard_priority_helpers.py" fs/susfs.c
python3 "$WILD_SCRIPTS/susfs_restore_context.py" "$PATCH" "$PWD"
python3 "$WILD_SCRIPTS/apply_susfs_compat.py" "$PWD" "$PATCH"
python3 "$WILD_SCRIPTS/susfs_fdinfo_fanotify_arity.py" "$PWD"
if find . -name '*.rej' -not -path './.git/*' | grep -q .; then
  find . -name '*.rej' -not -path './.git/*' -exec cat {} +
  die "SUSFS patch left rejects"
fi
find . -name '*.orig' -not -path './.git/*' -delete
if grep -q 'VMA_PAD_START(' fs/proc/task_mmu.c && ! grep -qE 'pgsize_migration|define VMA_PAD_START' fs/proc/task_mmu.c; then
  sed -i '1a #ifndef VMA_PAD_START\n#define VMA_PAD_START(vma) ((vma)->vm_end)\n#endif' fs/proc/task_mmu.c
  echo "added VMA_PAD_START fallback"
fi
rm -f "$PATCH"
missing=0
for sym in $(grep -rhoE '\bksu_[a-z0-9_]+\(' fs kernel include/linux drivers/input 2>/dev/null | tr -d '(' | sort -u); do
  grep -rqE "\b${sym}\b" "$KSU/kernel" || { echo "UNRESOLVED: $sym called by SUSFS hooks but missing from KernelSU"; missing=1; }
done
[ "$missing" = 0 ] || die "Official KernelSU does not provide every hook SUSFS calls"

# --------------------------------------------------------------------------------------------------------
say "4/12 NoMount (stable v2.3.1 @ ${NOMOUNT_PIN:0:8})"
[ ! -e fs/nomount ] || die "fs/nomount already exists"
retry git clone -q --no-checkout "$NOMOUNT_REPO" NoMount
git -C NoMount fetch -q --depth=1 origin "$NOMOUNT_PIN"
git -C NoMount checkout -q --detach "$NOMOUNT_PIN"
curl -fsSL --retry 5 --retry-all-errors -o "$WORK/nomount-setup.sh" \
  "https://raw.githubusercontent.com/maxsteeel/nomount/$NOMOUNT_PIN/kernel/setup.sh"
sh "$WORK/nomount-setup.sh" "$NOMOUNT_PIN"
[ -L fs/nomount ] || die "NoMount setup did not create fs/nomount symlink"
[ "$(git -C NoMount rev-parse HEAD)" = "$NOMOUNT_PIN" ] || die "NoMount moved off its pin"
grep -q 'nomount' fs/Makefile && grep -q 'nomount' fs/Kconfig || die "NoMount not wired into fs/Makefile and fs/Kconfig"

# --------------------------------------------------------------------------------------------------------
say "5/12 Baseband Guard (@ ${BBG_PIN:0:8})"
clone_at "$BBG_REPO" "$KROOT/Baseband-guard" "$BBG_PIN"
( cd "$KROOT"
  curl -fsSL --retry 5 --retry-all-errors -o "$WORK/bbg-setup.sh" \
    "https://raw.githubusercontent.com/vc-teahouse/Baseband-guard/$BBG_PIN/setup.sh"
  sh "$WORK/bbg-setup.sh" "$BBG_PIN" )
[ "$(git -C "$KROOT/Baseband-guard" rev-parse HEAD)" = "$BBG_PIN" ] || die "Baseband Guard moved off its pin"
sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' security/Kconfig
grep -q 'baseband_guard' security/Kconfig || die "baseband_guard missing from default CONFIG_LSM"
python3 - include/linux/lsm_count.h <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
if "BBG_ENABLED" in s:
    sys.exit(0)
block = ("#if IS_ENABLED(CONFIG_BBG)\n#define BBG_ENABLED 1,\n#else\n#define BBG_ENABLED\n#endif\n\n")
anchor = "/*\n *  There is a trailing comma"
if s.count(anchor) != 1 or s.count("\t\tCAPABILITIES_ENABLED\t\\\n") != 1:
    sys.exit("lsm_count.h anchors moved")
s = s.replace(anchor, block + anchor, 1)
s = s.replace("\t\tCAPABILITIES_ENABLED\t\\\n", "\t\tCAPABILITIES_ENABLED\t\\\n\t\tBBG_ENABLED\t\t\\\n", 1)
open(p, "w").write(s)
PY
grep -q 'BBG_ENABLED		\\' include/linux/lsm_count.h || die "lsm_count.h not patched"

# --------------------------------------------------------------------------------------------------------
say "6/12 Re-Kernel (@ ${REKERNEL_PIN:0:8})"
bash "$WORK/Re-Kernel/Integrate/patches.sh" || true
[ -f drivers/rekernel/rekernel.c ] || die "Re-Kernel driver files not copied"
# Fix Clang -Werror,-Wformat / -Wformat-extra-args in upstream Re-Kernel rekernel.c
python3 - drivers/rekernel/rekernel.c <<'PY'
import sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
reps = [
    ('seq_printf(m, "%d\\n", netlink_unit);', 'seq_printf(m, "%lu\\n", netlink_unit);'),
    ('pr_info("Created Re:Kernel server! NETLINK UNIT: %d\\n", netlink_unit);', 'pr_info("Created Re:Kernel server! NETLINK UNIT: %lu\\n", netlink_unit);'),
    ('sprintf(buff, "%d", netlink_unit);', 'sprintf(buff, "%lu", netlink_unit);'),
    (', task_uid(dst).val, rpc_type[type], -1);', ', task_uid(dst).val);'),
]
for old, new in reps:
    if old not in s:
        sys.exit(f"drivers/rekernel/rekernel.c: anchor missing: {old}")
    s = s.replace(old, new, 1)
open(p, "w", encoding="utf-8").write(s)
print("rekernel.c: fixed -Werror,-Wformat & -Wformat-extra-args")
PY
grep -q 'drivers/rekernel/Kconfig' drivers/Kconfig || die "Re-Kernel Kconfig hook missing"
grep -q 'rekernel/' drivers/Makefile || die "Re-Kernel Makefile hook missing"
grep -q 'rekernel_binder_transaction' drivers/android/binder.c || die "Re-Kernel binder.c hook missing"
grep -q 'rekernel_report' kernel/signal.c || die "Re-Kernel signal.c hook missing"
need_symbol REKERNEL

# --------------------------------------------------------------------------------------------------------
say "7/12 NTSync"
rm -f include/uapi/linux/ntsync.h drivers/misc/ntsync.c
apply_patch "$WP/ntsync/ntsync_compat_android16-6.12.patch"
apply_patch "$WP/ntsync/ntsync_base.patch"
if grep -qE '^\s*depends on BROKEN' drivers/misc/Kconfig; then
  python3 - drivers/misc/Kconfig <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
m = re.search(r'(config NTSYNC\n(?:\t.*\n|\n(?=\t))*)', s)
if not m: sys.exit("config NTSYNC block not found")
blk = m.group(1); new = blk.replace("\tdepends on BROKEN\n", "")
if blk == new: sys.exit("NTSYNC block has no 'depends on BROKEN'")
open(p, "w").write(s.replace(blk, new, 1))
PY
fi
need_symbol NTSYNC

# --------------------------------------------------------------------------------------------------------
say "8/12 Unicode bypass fix (WildKernels)"
if [ "${WITH_UNICODE:-true}" = true ]; then
  apply_patch "$WP/unicode_bypass_fix_6.1+.patch"
else
  echo "unicode fix skipped (WITH_UNICODE=false)"
fi

# --------------------------------------------------------------------------------------------------------
say "9/12 /proc/config.gz stealth masking (WildKernels fake_config.patch)"
apply_patch "$WP/fake_config.patch" -F3
python3 - kernel/Makefile <<'PY'
import sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
old = "CONFIG_FAKE_DISABLE ?="
hide = (
    "CONFIG_KSU CONFIG_KSU_SUSFS CONFIG_KSU_SUSFS_SUS_PATH CONFIG_KSU_SUSFS_SUS_MOUNT "
    "CONFIG_KSU_SUSFS_SUS_KSTAT CONFIG_KSU_SUSFS_SPOOF_UNAME CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS "
    "CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG CONFIG_KSU_SUSFS_OPEN_REDIRECT CONFIG_KSU_SUSFS_SUS_MAP "
    "CONFIG_NOMOUNT CONFIG_REKERNEL"
)
if old not in s:
    sys.exit("kernel/Makefile: CONFIG_FAKE_DISABLE anchor missing after fake_config.patch")
s = s.replace(old, f"CONFIG_FAKE_DISABLE ?= {hide}", 1)
open(p, "w", encoding="utf-8").write(s)
print("kernel/Makefile: configured /proc/config.gz stealth masking")
PY

# --------------------------------------------------------------------------------------------------------
say "10/12 BBRv3 (android16-6.12)"
if [ "${WITH_BBRV3:-true}" = true ]; then
  BBR3_PATCH="$WP/bbrv3/0001-net-tcp-backport-BBRv3-to-android16-6.12.patch"
  if [ -f "$BBR3_PATCH" ] && patch -p1 --dry-run --batch -F3 < "$BBR3_PATCH" >/dev/null 2>&1; then
    apply_patch "$BBR3_PATCH" -F3
    echo "BBRv3 patch applied cleanly"
  else
    echo "::warning::BBRv3 android16-6.12 patch did not apply cleanly to 6.12.69; falling back to stock BBR"
  fi
else
  echo "BBRv3 skipped (WITH_BBRV3=false)"
fi

# --------------------------------------------------------------------------------------------------------
say "11/12 GKI module list & ThinLTO C ashmem driver swap"
python3 "$WILD_SCRIPTS/cifs_modules_fix.py" "$PWD" fs/netfs/netfs.ko

if [ "${LTO:-thin}" != none ]; then
  echo "LTO=$LTO: Rust disabled, dropping rust_binder.ko and swapping in verified C ashmem"
  python3 "$WILD_SCRIPTS/cifs_modules_fix.py" "$PWD" drivers/android/binder/rust_binder.ko

  PIXEL=gki/aarch64/symbols/pixel
  [ -f "$PIXEL" ] || die "$PIXEL not found"
  sed -i -E '/^[[:space:]]*(RUST_BINDER_LAYOUT|__(traceiter|tracepoint)_android_vh_rust_binder_[a-z_]+)[[:space:]]*$/d' "$PIXEL"
  ! grep -qE 'rust_binder|RUST_BINDER' "$PIXEL" || die "Rust binder symbols still in $PIXEL"

  ASH=drivers/staging/android
  AC="$HERE/scripts/ashmem-c"
  for f in ashmem.rs ashmem_range.rs ashmem_shrinker.rs ashmem_toggle.rs shmem.rs ashmem_exports.c; do
    [ -f "$ASH/$f" ] || die "$ASH/$f missing: unexpected ashmem layout"
  done
  [ "$(sha256sum < "$AC/ashmem.c" | cut -d' ' -f1)" = 63bd518d3e739ae6a190b4fc8ebf9359c8745d5e579c6cdf562a8c8776f56089 ] || die "ashmem.c checksum mismatch"
  [ "$(sha256sum < "$AC/ashmem.h" | cut -d' ' -f1)" = 94fef78c005a36c16a298a293b28f2a999cce016ce8399818f60b9ed9ea3a4f1 ] || die "ashmem.h checksum mismatch"
  [ "$(sha256sum < "$ASH/uapi/ashmem.h" | cut -d' ' -f1)" = 32e4a2b6f0430e6607e36a1331c1d73661a1cd5e74262928bcbb4005ba571516 ] || die "uapi/ashmem.h mismatch"
  rm -f "$ASH/ashmem.rs" "$ASH/ashmem_range.rs" "$ASH/ashmem_shrinker.rs" "$ASH/ashmem_toggle.rs" "$ASH/shmem.rs" "$ASH/ashmem_exports.c"
  cp "$AC/ashmem.c" "$AC/ashmem.h" "$ASH/"
  cat "$AC/ashmem_exports.inc" >> "$ASH/ashmem.c"
  grep -q '^	depends on SHMEM && RUST$' "$ASH/Kconfig" || die "$ASH/Kconfig: ASHMEM dependency line not found"
  sed -i 's/^	depends on SHMEM && RUST$/	depends on SHMEM/' "$ASH/Kconfig"
  printf '%s\n' '# SPDX-License-Identifier: GPL-2.0' 'ccflags-y += -I$(src)			# needed for trace events' '' 'obj-$(CONFIG_ASHMEM)		+= ashmem.o' > "$ASH/Makefile"
  echo "ashmem: C driver (android16-6.12-2025-12_r63) + exports installed"
fi

# --------------------------------------------------------------------------------------------------------
say "12/12 WildKernels tuning patches (exact proven stable 18-patch set)"
if [ "${WITH_TUNING:-true}" != true ]; then
  echo "skipped (WITH_TUNING=false)"
else
  for p in optimized_mem_operations file_struct_8bytes_align reduce_cache_pressure mem_opt_prefetch \
           minimise_wakeup_time int_sqrt reduce_gc_thread_sleep_time f2fs_reduce_congestion reduce_freeze_timeout \
           disable_cache_hot_buddy f2fs_enlarge_min_fsync_blocks increase_ext4_default_commit_age \
           increase_sk_mem_packets reduce_pci_pme_wakeups silence_irq_cpu_logspam silence_system_logspam; do
    echo "-- $p"
    apply_patch "$WP/$p.patch" -F3
  done

  echo "-- clear_page_16bytes_align"
  sed 's/SYM_FUNC_START_PI(clear_page)/SYM_FUNC_START_PI(__pi_clear_page)/' "$WP/clear_page_16bytes_align.patch" > "$WORK/clear_page.patch"
  grep -q '__pi_clear_page' arch/arm64/lib/clear_page.S || die "arch/arm64/lib/clear_page.S missing __pi_clear_page"
  apply_patch "$WORK/clear_page.patch" -F3

  echo "-- avoid_extra_s2idle_wake_attempts"
  if sed -n '/^void pm_system_wakeup(void)/,/^}/p' drivers/base/power/wakeup.c | grep -q 'suspend_abort_fs_sync();'; then
    sed -i '/^void pm_system_wakeup(void)/,/^}/{/suspend_abort_fs_sync();/d}' drivers/base/power/wakeup.c
  fi
  apply_patch "$WP/avoid_extra_s2idle_wake_attempts.patch" -F3
fi

say "integration finished cleanly"
git -C "$K" status --short | head -60 || true
