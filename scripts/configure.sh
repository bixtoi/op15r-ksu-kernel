#!/usr/bin/env bash
# Write the required options (config/required.txt + workflow switches, plus the BBRv3 or BBRv1 default) into
# gki_defconfig and configure Kleaf for the OnePlus 15R vendor modules.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
source "$HERE/pins.env"
source "$HERE/scripts/lib.sh"
: "${KROOT:?}" "${WORK:?}"
K="$KROOT/common"
cd "$K"
DEFCONFIG=arch/arm64/configs/gki_defconfig
[ -f "$DEFCONFIG" ] || die "$DEFCONFIG missing"

REQ="$WORK/required.effective.txt"
required_config "$REQ"

say "defconfig: apply config/required.txt (+ workflow switches)"
grep -RhoE '^[[:space:]]*(menu)?config[[:space:]]+[A-Za-z0-9_]+' --include='Kconfig*' . | awk '{print $NF}' | sort -u > "$WORK/kconfig-symbols.txt"
echo "$(wc -l < "$WORK/kconfig-symbols.txt") Kconfig symbols in patched tree"

unknown=()
while IFS= read -r line; do
  line="${line%%#*}"; line="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"; [ -z "$line" ] && continue
  grep -qx "${line%%=*}" <(sed 's/^/CONFIG_/' "$WORK/kconfig-symbols.txt") || unknown+=("${line%%=*}")
done < "$REQ"
if [ "${#unknown[@]}" -gt 0 ]; then
  printf 'unknown Kconfig symbol: %s\n' "${unknown[@]}" >&2
  die "${#unknown[@]} required option(s) do not exist in this tree"
fi

while IFS= read -r line; do
  line="${line%%#*}"; line="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"; [ -z "$line" ] && continue
  key="${line%%=*}"; val="${line#*=}"
  case "$val" in
    y) bash scripts/config --file "$DEFCONFIG" --enable "$key" ;;
    n) bash scripts/config --file "$DEFCONFIG" --disable "$key" ;;
    \"*\") bash scripts/config --file "$DEFCONFIG" --set-str "$key" "${val//\"/}" ;;
    *) bash scripts/config --file "$DEFCONFIG" --set-val "$key" "$val" ;;
  esac
done < "$REQ"

# Enable BBRv3 as default if the BBRv3 patch landed; otherwise fall back to stock BBRv1
if grep -qx 'TCP_CONG_BBR3' "$WORK/kconfig-symbols.txt"; then
  echo "TCP congestion control: BBRv3 detected -> setting CONFIG_TCP_CONG_BBR3=y as default"
  bash scripts/config --file "$DEFCONFIG" --enable CONFIG_TCP_CONG_BBR3
  if grep -qx 'DEFAULT_BBR3' "$WORK/kconfig-symbols.txt"; then
    bash scripts/config --file "$DEFCONFIG" --disable CONFIG_DEFAULT_CUBIC
    bash scripts/config --file "$DEFCONFIG" --disable CONFIG_DEFAULT_BBR
    bash scripts/config --file "$DEFCONFIG" --enable CONFIG_DEFAULT_BBR3
    bash scripts/config --file "$DEFCONFIG" --set-str CONFIG_DEFAULT_TCP_CONG "bbr3"
  else
    bash scripts/config --file "$DEFCONFIG" --disable CONFIG_DEFAULT_CUBIC
    bash scripts/config --file "$DEFCONFIG" --enable CONFIG_DEFAULT_BBR
    bash scripts/config --file "$DEFCONFIG" --set-str CONFIG_DEFAULT_TCP_CONG "bbr"
  fi
else
  echo "TCP congestion control: using stock BBR as default"
  bash scripts/config --file "$DEFCONFIG" --disable CONFIG_DEFAULT_CUBIC
  bash scripts/config --file "$DEFCONFIG" --enable CONFIG_DEFAULT_BBR
  bash scripts/config --file "$DEFCONFIG" --set-str CONFIG_DEFAULT_TCP_CONG "bbr"
fi

grep -E '^CONFIG_(KSU|KPM|NOMOUNT|BBG|NTSYNC|RUST|SCHED_CLASS_EXT|ASHMEM|TCP_CONG_BBR|DEFAULT_TCP_CONG|DEFAULT_NET_SCH)=' "$DEFCONFIG"

say "build wiring (Kleaf)"
python3 - BUILD.bazel <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
m = re.search(r'common_kernel\(\n    name = "kernel_aarch64",\n', s)
if not m: sys.exit('BUILD.bazel: common_kernel(name = "kernel_aarch64") not found')
end = s.index('\n)\n', m.end())
if 'check_defconfig' in s[m.end():end]:
    print('kernel_aarch64 already sets check_defconfig'); sys.exit(0)
s = s[:m.end()] + '    check_defconfig = "disabled",\n' + s[m.end():]
open(p, 'w').write(s); print('check_defconfig disabled on kernel_aarch64')
PY
sed -i 's/check_defconfig//' build.config.gki 2>/dev/null || true

rm -rf android/abi_gki_protected_exports_*
perl -0pi -e 's/^\s*"protected_exports_list"\s*:\s*"android\/abi_gki_protected_exports_aarch64",\s*\n//mg' BUILD.bazel
perl -pi -e 's/^\s*protected_module_names_list\s*=\s*":[A-Za-z0-9_]*_protected_module_names",\s*\n//' BUILD.bazel
grep -q 'protected_exports_list' BUILD.bazel && die "protected_exports_list still referenced"
grep -q 'protected_module_names_list' BUILD.bazel && die "protected_module_names_list still referenced"
echo "protected exports/module lists removed"

VERSION_C=kernel/module/version.c
grep -q 'bad_version:' "$VERSION_C" || die "$VERSION_C has no bad_version label"
sed -i '/bad_version:/{:a;n;/return 0;/{s/return 0;/return 1;/;b};ba}' "$VERSION_C"
grep -A6 'bad_version:' "$VERSION_C" | grep -q 'return 1;' || die "module CRC bypass was not applied"
echo "module CRC bypass applied"

# MODULE_UNPROTECT = off (default) | no-rust-binder | all
# Builds with this change and the extra quiet-log patches together did not boot on the phone (hang at the
# first logo), while the same kernel without both boots. Until it is known which of the two is at fault,
# both are off by default and separately switchable.
# Android only lets unsigned modules import symbols that vendor modules export or that are on the KMI list.
# The GKI modules shipped in the phone's system_dlkm are signed with Google's build key, which this kernel
# does not have, so they count as unsigned, and six of them were refused on the phone with "Protected symbol":
# usbserial, ftdi_sio, cdc-acm, 9pnet_fd, rfcomm, rust_binder. Lift that restriction.
MODULE_UNPROTECT="${MODULE_UNPROTECT:-off}"
case "$MODULE_UNPROTECT" in
  off)
    echo "unsigned-module symbol protection left as stock (MODULE_UNPROTECT=off)" ;;
  no-rust-binder|all)
    python3 - kernel/module/main.c "$MODULE_UNPROTECT" <<'PY'
import sys
p, mode = sys.argv[1:3]; s = open(p, encoding="utf-8").read()
old = "\tis_vendor_module = !mod->sig_ok;\n"
if mode == "all":
    new = "\tis_vendor_module = false;\t/* op15r: stock system_dlkm modules are signed with a key this kernel lacks */\n"
else:
    # keep the stock restriction for rust_binder only: it runs Rust start-up code built against another kernel
    new = "\tis_vendor_module = !mod->sig_ok && !strcmp(mod->name, \"rust_binder\");\t/* op15r */\n"
if s.count(old) != 1:
    sys.exit(f"{p}: is_vendor_module anchor found {s.count(old)} times")
open(p, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
    grep -q 'is_vendor_module = .*op15r' kernel/module/main.c || die "unsigned-module symbol protection was not changed"
    echo "unsigned-module symbol protection: $MODULE_UNPROTECT" ;;
  *) die "MODULE_UNPROTECT must be off, no-rust-binder or all (got '$MODULE_UNPROTECT')" ;;
esac

say "release string & build banner: report the stock kernel identity"
# Stock:  6.12.69 + "-android16-6" (Kleaf: BRANCH + KMI_GENERATION) + "-g<sha>-ab<build>" (git + Google build
# number) + "-4k" (CONFIG_LOCALVERSION). An unstamped Kleaf build puts "-maybe-dirty" where the git part goes;
# put the stock value there instead, so uname -r, /proc/version and module vermagic are the stock strings
# without any runtime spoofing.
sed -i 's/-dirty//' scripts/setlocalversion
STAMP=../build/kernel/kleaf/impl/stamp.bzl
[ -f "$STAMP" ] || die "$STAMP not found"
ANCHOR="stable_scmversion_cmd = \"echo '-maybe-dirty'\""
[ "$(grep -cF "$ANCHOR" "$STAMP")" = 1 ] || die "stamp.bzl: unstamped scmversion anchor moved"
[[ "${STOCK_SCMVERSION:?}" =~ ^-g[0-9a-f]{12}-ab[0-9]+$ ]] || die "STOCK_SCMVERSION has an unexpected shape: $STOCK_SCMVERSION"
sed -i "s/echo '-maybe-dirty'/echo '${STOCK_SCMVERSION}'/" "$STAMP"
grep -qF "stable_scmversion_cmd = \"echo '${STOCK_SCMVERSION}'\"" "$STAMP" || die "stamp.bzl: stock scmversion not applied"
echo "kernel release will be: $STOCK_RELEASE"

# `uname -v`: an unstamped build says "Thu Jan  1 00:00:00 UTC 1970". Use the stock build's timestamp.
TS_ANCHOR='build-timestamp = $(or $(KBUILD_BUILD_TIMESTAMP), $(build-timestamp-auto))'
[ "$(grep -cxF "$TS_ANCHOR" init/Makefile)" = 1 ] || die "init/Makefile: build-timestamp anchor moved"
[[ "${STOCK_UTS_TIMESTAMP:?}" =~ ^[A-Za-z0-9\ :]+$ ]] || die "STOCK_UTS_TIMESTAMP has unexpected characters"
python3 - init/Makefile "$TS_ANCHOR" "build-timestamp = ${STOCK_UTS_TIMESTAMP}" <<'PY'
import sys
p, old, new = sys.argv[1:4]
s = open(p, encoding="utf-8").read()
if s.count(old + "\n") != 1:
    sys.exit("init/Makefile: build-timestamp anchor not found exactly once")
open(p, "w", encoding="utf-8").write(s.replace(old + "\n", new + "\n", 1))
PY
grep -qxF "build-timestamp = ${STOCK_UTS_TIMESTAMP}" init/Makefile || die "init/Makefile: stock build timestamp not applied"
echo "uname -v will be: #1 SMP PREEMPT $STOCK_UTS_TIMESTAMP"

if [ -f tools/bpf/resolve_btfids/Makefile ]; then
  echo 'override KBUILD_HOSTLDFLAGS += --sysroot=/' >> tools/bpf/resolve_btfids/Makefile
  echo 'override LDFLAGS += --sysroot=/' >> tools/bpf/resolve_btfids/Makefile
fi

EXCL="$(git rev-parse --git-path info/exclude)"; mkdir -p "$(dirname "$EXCL")"; echo '/NoMount/' >> "$EXCL"
git add -A . >/dev/null 2>&1 || true
git -c user.name=ci -c user.email=ci@localhost commit -qm "op15r-ksu-kernel (nova): integrated tree" || true
