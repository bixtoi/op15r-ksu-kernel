#!/usr/bin/env bash
# Apply every source-level change to $KROOT/common for the OnePlus 15R SukiSU Nova kernel.
# Strict: every pin is SHA-verified, every anchor is asserted, and any reject is fatal.
#
#   KROOT  workspace holding the repo-synced kernel tree ($KROOT/common is kernel/common)
#   WORK   scratch directory for the pinned upstream clones
#
# Switches (all set by the workflow):
#   LTO              thin | full | none
#   RUST_MODE        auto  -> Rust is kept only when LTO=none (what the tree's Kconfig allows)
#                    keep  -> EXPERIMENTAL: keep Rust with LTO (Rust objects stay native, C code is LTO'd)
#   FULL_LTO_INLINE  link-time inline threshold for LTO=full, or "default" for LLVM's own threshold
#   NOVA_PIN_OVERRIDE  full 40-char sha of another commit on Nova's builtin branch
#   WITH_NTSYNC / WITH_BBRV3 / WITH_TUNING / WITH_UNICODE   true | false
#   TUNING_SKIP      space-separated tuning patch names to leave out (default: the two that change failure behaviour)
#   WITH_HIDE_ADB    true | false   hide /dev/socket/adbd and @jdwp-control from app UIDs (in-kernel, no module)
#   WITH_KSU_QUIET   true | false   CONFIG_KSU_NOPRINTK (handled by required_config in lib.sh)
#   WITH_QUIET_EXTRA true | false   also silence NoMount, the BBG banner, the LSM name and userspace log lines
#                                   (default false: not yet proven to boot on the phone)
#
# Order matters: SUSFS first (modifies fs/ and include/linux/), then NoMount, Baseband Guard, the rest.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
source "$HERE/pins.env"
source "$HERE/scripts/lib.sh"
: "${KROOT:?}" "${WORK:?}"
K="$KROOT/common"
[ -d "$K/fs" ] || die "no kernel tree at $K"
mkdir -p "$WORK"
cd "$K"
LTO="${LTO:-thin}"
RUST_MODE="${RUST_MODE:-auto}"
NOVA_PIN="$(nova_pin)"
rust_kept && RUST_KEPT=true || RUST_KEPT=false
echo "LTO=$LTO  RUST_MODE=$RUST_MODE  rust kept: $RUST_KEPT  Nova @ ${NOVA_PIN:0:12}"

# --------------------------------------------------------------------------------------------------------
say "1/12 fetch pinned upstreams"
clone_at "$NOVA_REPO"          "$KROOT/KernelSU"        "$NOVA_PIN"
clone_at "$SUSFS_REPO"         "$WORK/susfs4ksu"        "$SUSFS_PIN"
clone_at "$WILD_PATCHES_REPO"  "$WORK/wild-patches"     "$WILD_PATCHES_PIN"
clone_at "$WILD_GKI_REPO"      "$WORK/wild-gki"         "$WILD_GKI_PIN"
WILD_SCRIPTS="$WORK/wild-gki/.github/scripts"
WP="$WORK/wild-patches/common"

# --------------------------------------------------------------------------------------------------------
say "2/12 SukiSU Nova (Forgejo builtin @ ${NOVA_PIN:0:8}), Nova signing key only"
NOVA="$KROOT/KernelSU"
[ -d "$NOVA/kernel/kbuild-config" ] || die "Nova checkout missing kernel/kbuild-config/"
short=$(git -C "$NOVA" rev-parse --short=8 HEAD)
KSU_VER="${NOVA_VERSION_CODE:?}"
TAG="${NOVA_VERSION_TAG:?}"
if [ -n "${MANAGER_VERSION_CODE:-}" ] && [ "$MANAGER_VERSION_CODE" -gt "$KSU_VER" ]; then
  KSU_VER="$MANAGER_VERSION_CODE"
fi
echo "Nova kernel version: $KSU_VER ($TAG-$short@builtin)"

# version.mk asks the network and git for the version; the Kleaf sandbox has neither, so pin it here.
# cflags.mk builds core/init.o with -g0, which gendwarfksyms (LTO=none) rejects for exported symbols.
python3 - "$NOVA/kernel/kbuild-config/version.mk" "$NOVA/kernel/kbuild-config/cflags.mk" "$KSU_VER" "$TAG-$short@builtin" <<'PY'
import re, sys
ver_mk, cflags_mk, ver, full = sys.argv[1:5]

s = open(ver_mk, encoding="utf-8").read()
s = re.sub(r'^\$\(shell .*fetch --unshallow.*\)$', '# unshallow disabled for hermetic Kleaf build', s, flags=re.M)
s = re.sub(r'^KSU_RELEASE_VER\s*:=.*$', f'KSU_RELEASE_VER  := {full}', s, count=1, flags=re.M)
s = re.sub(r'^RELEASE_COMMITS\s*:=.*$', 'RELEASE_COMMITS  :=', s, count=1, flags=re.M)
s, n1 = re.subn(r'^KSU_VERSION\s*:=.*$', f'KSU_VERSION     := {ver}', s, count=1, flags=re.M)
s, n2 = re.subn(r'^KSU_VERSION_FULL\s*:=.*$', f'KSU_VERSION_FULL := {full}', s, count=1, flags=re.M)
if (n1, n2) != (1, 1):
    sys.exit(f"version.mk anchors moved: version={n1} full={n2}")
if "curl" in "".join(l for l in s.splitlines() if l.startswith(("KSU_RELEASE_VER", "RELEASE_COMMITS"))).lower():
    sys.exit("version.mk still reaches for the network")
open(ver_mk, "w", encoding="utf-8").write(s)

c = open(cflags_mk, encoding="utf-8").read()
c, n3 = re.subn(r'^(CFLAGS_core/init\.o \+= )-g0 ', r'\1', c, count=1, flags=re.M)
if n3 != 1:
    sys.exit(f"cflags.mk -g0 anchor moved: matches={n3}")
open(cflags_mk, "w", encoding="utf-8").write(c)
print(f"version.mk pinned ({ver} / {full}); cflags.mk -g0 removed")
PY
grep -E '^KSU_PACKAGE_NAME|^KSU_EXPECTED_(SIZE|HASH)' "$NOVA/kernel/kbuild-config/manager.mk"
grep -q "^KSU_EXPECTED_HASH := ${NOVA_CERT_SHA256}\$" "$NOVA/kernel/kbuild-config/manager.mk" \
  || die "Nova manager.mk does not carry the expected official signing hash"

# Upstream trusts five manager signing keys, one of them the public AOSP-style dummy.keystore that anyone
# can sign with. Keep only the official SukiSU Nova key.
python3 - "$NOVA/kernel/manager/apk_sign.c" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
m = re.search(r'bool is_manager_apk\(char \*path\)\n\{\n(.*?)\n\}\n', s, flags=re.S)
if not m or 'EXPECTED_SIZE, EXPECTED_HASH' not in m.group(1):
    sys.exit("apk_sign.c: is_manager_apk() anchor moved")
body = "\t// op15r: official SukiSU Nova signing key only\n\treturn check_v2_signature(path, EXPECTED_SIZE, EXPECTED_HASH);"
s = s[:m.start(1)] + body + s[m.end(1):]
open(p, "w", encoding="utf-8").write(s)
print("is_manager_apk: restricted to the SukiSU Nova signing key")
PY
for h in 4359c171f325 56695cfa454a 484fcba6e6c4 b9ee6759de47; do
  ! grep -rq "$h" "$NOVA/kernel" || die "foreign manager signature $h still in Nova source"
done

# Upstream bug on Linux >= 6.4: struct selinux_state still exists (so KSU_COMPAT_HAS_SELINUX_STATE is set),
# but avc_has_perm() dropped its state argument in 6.4.
python3 - "$NOVA/kernel/include/util.h" <<'PY'
import sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
old = "#if defined(KSU_COMPAT_HAS_SELINUX_STATE)\n#define ksu_avc_has_perm_compat(...) avc_has_perm(&selinux_state, __VA_ARGS__)\n"
new = "#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 4, 0) && defined(KSU_COMPAT_HAS_SELINUX_STATE)\n#define ksu_avc_has_perm_compat(...) avc_has_perm(&selinux_state, __VA_ARGS__)\n"
if new in s:
    print("util.h: ksu_avc_has_perm_compat already guarded for Linux >= 6.4")
elif old in s:
    open(p, "w", encoding="utf-8").write(s.replace(old, new, 1))
    print("util.h: fixed ksu_avc_has_perm_compat guard for Linux >= 6.4")
elif "ksu_avc_has_perm_compat" not in s:
    print("util.h: ksu_avc_has_perm_compat no longer defined here (upstream reworked it), nothing to fix")
else:
    sys.exit("util.h: ksu_avc_has_perm_compat anchor moved")
PY

[ -e drivers/kernelsu ] && die "drivers/kernelsu already exists"
ln -s "$(realpath --relative-to=drivers "$NOVA/kernel")" drivers/kernelsu
printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
[ "$(grep -c '^endmenu' drivers/Kconfig)" = 1 ] || die "drivers/Kconfig does not have exactly one endmenu"
sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || die "Kconfig hook not inserted"

# --------------------------------------------------------------------------------------------------------
say "3/12 SUSFS (gki-android16-6.12 @ ${SUSFS_PIN:0:8}, includes isolated-process fix)"
PATCH=50_add_susfs_in_gki-android16-6.12.patch
cp "$WORK/susfs4ksu/kernel_patches/fs/"*             fs/
cp "$WORK/susfs4ksu/kernel_patches/include/linux/"*  include/linux/
cp "$WORK/susfs4ksu/kernel_patches/$PATCH" .
# Nova's builtin branch already carries the KernelSU-side SUSFS glue: 10_enable_susfs_for_ksu.patch is NOT applied.
# susfs4ksu has no no-op stubs for SUSFS_LOGI_RL / SUSFS_LOGE_RL when CONFIG_KSU_SUSFS_ENABLE_LOG=n:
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
  grep -rqE "\b${sym}\b" "$NOVA/kernel" || { echo "UNRESOLVED: $sym called by SUSFS hooks but missing from Nova"; missing=1; }
done
[ "$missing" = 0 ] || die "Nova does not provide every hook SUSFS calls"

# --------------------------------------------------------------------------------------------------------
say "3b/12 ADB / JDWP socket hiding for app UIDs (needs the SUSFS helpers just installed)"
# Same patch program that built and ran in op15r-nova-esports against this exact tree and SUSFS pin.
# Compiled in and always active for UIDs >= 10000: no module, no boot script, no runtime switch.
if [ "${WITH_HIDE_ADB:-true}" = true ]; then
  python3 "$HERE/scripts/apply-hide-adb-jdwp.py" "$PWD"
  grep -q 'susfs_is_hidden_adb_jdwp_addr' net/unix/af_unix.c || die "ADB/JDWP hiding not present in af_unix.c"
else
  echo "skipped (WITH_HIDE_ADB=false)"
fi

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
# Static LSM slot allocation so the bpf LSM is not dropped at boot (6 LSMs in total)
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
say "5b/12 quiet kernel log: no line that names a root component"
# CONFIG_KSU_NOPRINTK silences KernelSU itself. Found on the phone after that: NoMount's own messages and its
# "Key type nomount registered" line, the Baseband Guard banner, baseband_guard in the "LSM: initializing"
# line, and lines that userspace writes into the kernel log (the Nova preinit banner, NoMount's boot script).
# Baseband Guard's messages about a blocked write are kept: those are worth seeing.
if [ "${WITH_QUIET_EXTRA:-false}" = true ]; then
  python3 - "$K" "$KROOT/Baseband-guard/baseband_guard.c" <<'PY'
import re, sys
k, bbg = sys.argv[1:3]

def edit(path, pairs, regex=False):
    s = open(path, encoding="utf-8").read()
    for old, new, want in pairs:
        if regex:
            s, n = re.subn(old, new, s, flags=re.M)
        else:
            n = s.count(old)
            s = s.replace(old, new)
        if n != want:
            sys.exit(f"{path}: expected {want} match(es) of {old!r}, found {n}")
    open(path, "w", encoding="utf-8").write(s)
    print(f"quiet: patched {path}")

# NoMount: nm_debug / nm_info / nm_warn / nm_err become no-ops (arguments are still type-checked)
edit(f"{k}/NoMount/kernel/src/nomount.h",
     [(r'^(#define nm_(?:debug|info|warn|err)\(fmt, \.\.\.\)\s+)printk\(KERN_[A-Z]+ ', r'\1no_printk(', 4)], regex=True)

# keyring core: do not announce NoMount's key type
edit(f"{k}/security/keys/key.c",
     [('\tpr_notice("Key type %s registered\\n", ktype->name);\n',
       '\tif (strcmp(ktype->name, "nomount"))\n\t\tpr_notice("Key type %s registered\\n", ktype->name);\n', 1)])

# LSM core: leave baseband_guard out of the "LSM: initializing lsm=..." boot line
edit(f"{k}/security/security.c",
     [('\tfor (lsm = ordered_lsms; *lsm; lsm++)\n\t\tif (is_enabled(*lsm))\n\t\t\tpr_cont("%s%s", first++ == 0 ? "" : ",", (*lsm)->name);\n',
       '\tfor (lsm = ordered_lsms; *lsm; lsm++)\n\t\tif (is_enabled(*lsm) && strcmp((*lsm)->name, "baseband_guard"))\n\t\t\tpr_cont("%s%s", first++ == 0 ? "" : ",", (*lsm)->name);\n', 1)])

# Baseband Guard: drop the three banner lines printed at boot
edit(bbg, [('pr_info("baseband_guard power by', 'no_printk("baseband_guard power by', 1),
           ('pr_info("baseband_guard repo:', 'no_printk("baseband_guard repo:', 1),
           ('pr_info("baseband_guard version:', 'no_printk("baseband_guard version:', 1)])

# /dev/kmsg: drop lines written by userspace that name a root component
edit(f"{k}/kernel/printk/printk.c",
     [('\tdevkmsg_emit(facility, level, "%s", line);\n\tkfree(buf);\n\treturn ret;\n',
       '\t{\n'
       '\t\t/* op15r: userspace log lines naming a root component are not recorded */\n'
       '\t\tstatic const char *const hide[] = {\n'
       '\t\t\t"ksu_preinit", "KernelSU", "kernelsu", "SukiSU", "sukisu",\n'
       '\t\t\t"nomount", "NoMount", "susfs", "SUSFS", "zygisk",\n'
       '\t\t};\n'
       '\t\tsize_t i;\n\n'
       '\t\tfor (i = 0; i < ARRAY_SIZE(hide); i++) {\n'
       '\t\t\tif (strstr(line, hide[i])) {\n'
       '\t\t\t\tkfree(buf);\n'
       '\t\t\t\treturn ret;\n'
       '\t\t\t}\n'
       '\t\t}\n'
       '\t}\n'
       '\tdevkmsg_emit(facility, level, "%s", line);\n\tkfree(buf);\n\treturn ret;\n', 1)])
PY
else
  echo "skipped (WITH_QUIET_EXTRA=false)"
fi

# --------------------------------------------------------------------------------------------------------
say "6/12 NTSync (Wine / Winlator / GameHub synchronisation primitives)"
if [ "${WITH_NTSYNC:-true}" = true ]; then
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
else
  echo "NTSync skipped (WITH_NTSYNC=false)"
fi

# --------------------------------------------------------------------------------------------------------
say "7/12 Unicode bypass fix (WildKernels)"
if [ "${WITH_UNICODE:-true}" = true ]; then
  apply_patch "$WP/unicode_bypass_fix_6.1+.patch"
else
  echo "unicode fix skipped (WITH_UNICODE=false)"
fi

# --------------------------------------------------------------------------------------------------------
say "8/12 /proc/config.gz stealth (root symbols removed, not just flipped to 'is not set')"
# A stock GKI config has no CONFIG_KSU* / CONFIG_KPM / CONFIG_NOMOUNT / CONFIG_BBG lines at all, so a
# "# CONFIG_KSU is not set" line reveals a patched tree as clearly as "=y". The embedded config is therefore
# filtered: every such line and its menu header is deleted, and baseband_guard is cut out of CONFIG_LSM.
cp "$HERE/scripts/config_stealth.awk" kernel/config_stealth.awk
python3 - kernel/Makefile <<'PY'
import sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
old = "$(obj)/config_data: $(KCONFIG_CONFIG) FORCE\n\t$(call filechk,cat)\n"
new = ("filechk_config_stealth = $(AWK) -f $(srctree)/kernel/config_stealth.awk $<\n\n"
       "$(obj)/config_data: $(KCONFIG_CONFIG) $(srctree)/kernel/config_stealth.awk FORCE\n"
       "\t$(call filechk,config_stealth)\n")
if s.count(old) != 1:
    sys.exit("kernel/Makefile: config_data rule anchor moved")
open(p, "w", encoding="utf-8").write(s.replace(old, new, 1))
print("kernel/Makefile: /proc/config.gz is generated through config_stealth.awk")
PY

# --------------------------------------------------------------------------------------------------------
say "9/12 BBRv3 (android16-6.12)"
if [ "${WITH_BBRV3:-true}" = true ]; then
  BBR3_PATCH="$WP/bbrv3/0001-net-tcp-backport-BBRv3-to-android16-6.12.patch"
  if [ -f "$BBR3_PATCH" ] && patch -p1 --dry-run --batch -F3 < "$BBR3_PATCH" >/dev/null 2>&1; then
    apply_patch "$BBR3_PATCH" -F3
    # Upstream typo in the patch: `default "bbr3" if DEFAULT_BBR` -> DEFAULT_BBR3
    sed -i 's/default "bbr3" if DEFAULT_BBR$/default "bbr3" if DEFAULT_BBR3/' net/ipv4/Kconfig
    grep -q 'default "bbr3" if DEFAULT_BBR3' net/ipv4/Kconfig || die "BBRv3 Kconfig default line not fixed"
    echo "BBRv3 patch applied cleanly (DEFAULT_BBR3 Kconfig typo fixed)"
  else
    echo "::warning::BBRv3 android16-6.12 patch did not apply cleanly to 6.12.69; falling back to stock BBR"
  fi
else
  echo "BBRv3 skipped (WITH_BBRV3=false)"
fi

# --------------------------------------------------------------------------------------------------------
say "10/12 Full-LTO link-time inline budget"
if [ "$LTO" = full ]; then
  INLINE="${FULL_LTO_INLINE:-0}"
  if [ "$INLINE" = default ]; then
    echo "full LTO: LLVM default link-time inline threshold (largest Image; the size gate decides if it fits)"
  else
    [[ "$INLINE" =~ ^[0-9]+$ ]] || die "FULL_LTO_INLINE must be a number or 'default', got '$INLINE'"
    grep -q '^KBUILD_LDFLAGS += -mllvm -import-instr-limit=5$' Makefile || die "Makefile: import-instr-limit line not found"
    sed -i "/^KBUILD_LDFLAGS += -mllvm -import-instr-limit=5\$/a ifdef CONFIG_LTO_CLANG_FULL\\nKBUILD_LDFLAGS += -mllvm -inline-threshold=${INLINE} -mllvm -inlinehint-threshold=${INLINE} -mllvm -hot-callsite-threshold=${INLINE}\\nendif" Makefile
    grep -q "inline-threshold=${INLINE}" Makefile || die "full-LTO inline cap not applied"
    echo "full LTO: link-time inline threshold capped at ${INLINE}"
  fi
else
  echo "not a full-LTO build, nothing to do"
fi

# --------------------------------------------------------------------------------------------------------
say "11/12 Rust vs LTO"
if [ "$LTO" = none ]; then
  echo "LTO=none: stock arrangement, Rust ashmem + rust_binder.ko kept, nothing to patch"
elif [ "$RUST_KEPT" = true ]; then
  echo "EXPERIMENTAL: keeping Rust with LTO=$LTO"
  # The tree forbids RUST with LTO twice:
  #   a) RUST needs GENDWARFKSYMS when MODVERSIONS is on, and GENDWARFKSYMS needs ELF objects (!LTO)
  #   b) RUST + DEBUG_INFO_BTF needs !LTO, because Android turns Rust objects into LTO bitcode
  #      (RUST_INLINE_HELPERS runs them through clang with KBUILD_CFLAGS), so Rust debug info ends up in C
  #      compile units and pahole's --lang_exclude=rust can no longer keep it out of BTF.
  # Fix for (b): compile the Rust objects to native code exactly like the non-LTO stock build does. They are
  # then linked as ordinary objects (like assembly), never merged with C, and BTF stays clean.
  # Fix for (a): fall back to genksyms; Rust exports get their CRC from rust/exports.c (`extern int sym`).
  # Vendor modules already load through the CRC bypass in configure.sh, as with every LTO build.
  # Also turn off rustc's function merging: with kCFI, two identical Rust functions of different types would
  # be folded into one body carrying a single CFI type hash, and an indirect call to the other one traps.
  # Later Android common kernels carry this as "kbuild: rust: disable function merging unconditionally";
  # this tag does not have it yet.
  # And emit no debug info for Rust: for an LTO-built vmlinux pahole merges all compile units, so its
  # --lang_exclude=rust cannot keep Rust types out of BTF even when the Rust objects are native. The first
  # build of this mode put 5265 Rust names into .BTF (+3.8 MiB, and a BTF the kernel refuses to parse).
  python3 - init/Kconfig scripts/Makefile.build rust/Makefile Makefile scripts/Makefile.debug <<'PY'
import sys
kconfig, mkbuild, rustmk, topmk, dbgmk = sys.argv[1:6]

def edit(path, pairs):
    s = open(path, encoding="utf-8").read()
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f"{path}: anchor not found exactly once: {old!r} ({s.count(old)})")
        s = s.replace(old, new, 1)
    open(path, "w", encoding="utf-8").write(s)
    print(f"patched {path} ({len(pairs)} edit(s))")

edit(kconfig, [
    ("\tdepends on !MODVERSIONS || GENDWARFKSYMS\n\tdepends on !GCC_PLUGIN_RANDSTRUCT\n",
     "\tdepends on !GCC_PLUGIN_RANDSTRUCT\n"),
    ("\tdepends on !DEBUG_INFO_BTF || (PAHOLE_HAS_LANG_EXCLUDE && !LTO)\n",
     "\tdepends on !DEBUG_INFO_BTF || PAHOLE_HAS_LANG_EXCLUDE\n"),
])
native = "$(CC) $(CLANG_FLAGS) $(filter-out $(CC_FLAGS_LTO),$(KBUILD_CFLAGS)) -Wno-override-module -c"
lto = "$(CC) $(CLANG_FLAGS) $(KBUILD_CFLAGS) -Wno-override-module -c"
edit(mkbuild, [(lto, native)])
edit(rustmk, [
    (lto, native),
    ("$(CC) $(filter-out $(CFLAGS_REMOVE_helpers/helpers.o), $(c_flags))",
     "$(CC) $(filter-out $(CC_FLAGS_LTO) $(CFLAGS_REMOVE_helpers/helpers.o), $(c_flags))"),
    ("ifdef CONFIG_MODVERSIONS\ncmd_gendwarfksyms = ", "ifdef CONFIG_GENDWARFKSYMS\ncmd_gendwarfksyms = "),
])
if "merge-functions" in open(topmk, encoding="utf-8").read():
    print("Makefile already sets -Zmerge-functions, left alone")
else:
    edit(topmk, [("KBUILD_RUSTFLAGS += $(KBUILD_RUSTFLAGS-y)\n",
                  "KBUILD_RUSTFLAGS += $(KBUILD_RUSTFLAGS-y)\nKBUILD_RUSTFLAGS += -Zmerge-functions=disabled\n")])
edit(dbgmk, [("DEBUG_RUSTFLAGS\t+= -Cdebuginfo=1\n", "DEBUG_RUSTFLAGS\t+= -Cdebuginfo=0\n"),
             ("DEBUG_RUSTFLAGS\t+= -Cdebuginfo=2\n", "DEBUG_RUSTFLAGS\t+= -Cdebuginfo=0\n")])
PY
else
  echo "LTO=$LTO: Kconfig turns Rust off, dropping rust_binder.ko and swapping in the verified C ashmem driver"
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
say "12/12 WildKernels tuning patches (18-patch set, minus TUNING_SKIP)"
# TUNING_SKIP: space-separated patch names to leave out. The default drops the two patches that change what
# happens when something goes wrong rather than how fast the normal path is:
#   reduce_freeze_timeout             freezer gives up after 1 s instead of 20 s and ignores writes to
#                                     /sys/power/pm_freeze_timeout, so a slow freeze under load aborts suspend
#   increase_ext4_default_commit_age  ext4 journal commit every 30 s instead of 5 s (reaches ext4 only; those
#                                     partitions gain nothing and can lose up to 30 s of updates on a crash)
# Pass an empty TUNING_SKIP for the full set that ran on the phone before.
TUNING_ALL="optimized_mem_operations file_struct_8bytes_align reduce_cache_pressure mem_opt_prefetch \
minimise_wakeup_time int_sqrt reduce_gc_thread_sleep_time f2fs_reduce_congestion reduce_freeze_timeout \
disable_cache_hot_buddy f2fs_enlarge_min_fsync_blocks increase_ext4_default_commit_age \
increase_sk_mem_packets reduce_pci_pme_wakeups silence_irq_cpu_logspam silence_system_logspam \
clear_page_16bytes_align avoid_extra_s2idle_wake_attempts"
TUNING_SKIP="${TUNING_SKIP-reduce_freeze_timeout increase_ext4_default_commit_age}"
tuning_skipped() { case " $TUNING_SKIP " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
if [ "${WITH_TUNING:-true}" != true ]; then
  echo "skipped (WITH_TUNING=false)"
else
  for s in $TUNING_SKIP; do
    case " $TUNING_ALL " in *" $s "*) ;; *) die "TUNING_SKIP names an unknown tuning patch: '$s'" ;; esac
  done
  applied=0
  for p in $TUNING_ALL; do
    if tuning_skipped "$p"; then echo "-- $p: left out (TUNING_SKIP)"; continue; fi
    echo "-- $p"
    case "$p" in
      clear_page_16bytes_align)
        sed 's/SYM_FUNC_START_PI(clear_page)/SYM_FUNC_START_PI(__pi_clear_page)/' "$WP/clear_page_16bytes_align.patch" > "$WORK/clear_page.patch"
        grep -q '__pi_clear_page' arch/arm64/lib/clear_page.S || die "arch/arm64/lib/clear_page.S missing __pi_clear_page"
        apply_patch "$WORK/clear_page.patch" -F3 ;;
      avoid_extra_s2idle_wake_attempts)
        if sed -n '/^void pm_system_wakeup(void)/,/^}/p' drivers/base/power/wakeup.c | grep -q 'suspend_abort_fs_sync();'; then
          sed -i '/^void pm_system_wakeup(void)/,/^}/{/suspend_abort_fs_sync();/d}' drivers/base/power/wakeup.c
        fi
        apply_patch "$WP/avoid_extra_s2idle_wake_attempts.patch" -F3 ;;
      *)
        apply_patch "$WP/$p.patch" -F3 ;;
    esac
    applied=$((applied + 1))
  done
  echo "tuning: $applied patch(es) applied, left out: ${TUNING_SKIP:-none}"
fi

say "integration finished cleanly"
git -C "$K" status --short | head -60 || true
