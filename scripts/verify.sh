#!/usr/bin/env bash
# Post-build verification gate. Exits non-zero if ANY required option, LSM slot, official KernelSU cert,
# ashmem export, or root feature is missing from the final built kernel.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
source "$HERE/pins.env"
source "$HERE/scripts/lib.sh"
: "${KROOT:?}" "${OUT:?OUT = directory to copy reports into}" "${LTO:=thin}"
cd "$KROOT"
mkdir -p "$OUT"
fail=0
bad() { echo "FAIL: $*"; fail=1; }

CFG=$(find bazel-bin/common -name .config -path '*kernel_aarch64*' 2>/dev/null | head -1)
IMG=bazel-bin/common/kernel_aarch64/Image
SYMVERS=$(find bazel-bin/common -name Module.symvers 2>/dev/null | head -1)
[ -f "$CFG" ] || { echo "FAIL: final .config not found"; exit 1; }
[ -f "$IMG" ] || [ "${CONFIG_ONLY:-0}" = 1 ] || { echo "FAIL: Image not found"; exit 1; }
cp "$CFG" "$OUT/final.config"
[ -n "$SYMVERS" ] && cp "$SYMVERS" "$OUT/Module.symvers"
echo "final config: $CFG"

say "1. every option in config/required.txt"
n=0
while IFS= read -r line; do
  line="${line%%#*}"; line="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"; [ -z "$line" ] && continue
  key="${line%%=*}"; val="${line#*=}"; n=$((n + 1))
  case "$val" in
    y) grep -qx "${key}=y" "$CFG" || bad "$key=y not in final config ($(grep -E "^(# )?${key}[= ]" "$CFG" || echo absent))" ;;
    n) grep -qE "^(# ${key} is not set|${key}=n)$" "$CFG" || ! grep -q "^${key}=" "$CFG" || bad "$key should be off but is $(grep "^${key}=" "$CFG")" ;;
    *) grep -qx "${key}=${val}" "$CFG" || bad "$key=$val not in final config ($(grep -E "^${key}=" "$CFG" || echo absent))" ;;
  esac
done < "$HERE/config/required.txt"
echo "$n options checked"

say "2. LTO mode & TCP congestion control"
want="CONFIG_LTO_CLANG_$(echo "$LTO" | tr a-z A-Z)=y"
[ "$LTO" = none ] && want="CONFIG_LTO_NONE=y"
grep -qx "$want" "$CFG" && echo "ok: $want" || bad "$want not in final config ($(grep -E '^CONFIG_LTO' "$CFG" | tr '\n' ' '))"
grep -E '^CONFIG_(TCP_CONG_BBR|DEFAULT_BBR|DEFAULT_TCP_CONG)' "$CFG" || true
if grep -qx 'CONFIG_TCP_CONG_BBR3=y' "$CFG"; then
  grep -qx 'CONFIG_DEFAULT_TCP_CONG="bbr3"' "$CFG" && echo 'ok: DEFAULT_TCP_CONG="bbr3"' || bad 'BBRv3 enabled but CONFIG_DEFAULT_TCP_CONG is not "bbr3"'
fi

say "3. LSM order and static slots"
lsm=$(sed -n 's/^CONFIG_LSM="\(.*\)"/\1/p' "$CFG")
echo "CONFIG_LSM=$lsm"
case ",$lsm," in *,baseband_guard,*) ;; *) bad "baseband_guard missing from CONFIG_LSM" ;; esac
case ",$lsm," in *,bpf,*) ;; *) bad "bpf missing from CONFIG_LSM" ;; esac
grep -q 'BBG_ENABLED' include/linux/lsm_count.h 2>/dev/null || grep -q 'BBG_ENABLED' common/include/linux/lsm_count.h || bad "BBG not counted in MAX_LSM_COUNT"

if [ "${CONFIG_ONLY:-0}" = 1 ]; then
  [ "$fail" = 0 ] && echo "CONFIG CHECKS PASSED" || { echo "CONFIG CHECKS FAILED"; exit 1; }
  exit 0
fi

say "4. Image binary contents & KernelSU manager signing key"
EXPECTED_KSU_HASH="${KSU_CUSTOM_HASH:-c371061b19d8c7d7d6133c6a9bafe198fa944e50c1b31c9d8daa8d7f1fc2d2d6}"
python3 -I - "$IMG" "$STOCK_RELEASE" "$EXPECTED_KSU_HASH" <<'PY' || fail=1
import re, sys
img = open(sys.argv[1], "rb").read()
stock = sys.argv[2]
want_hash = sys.argv[3].encode()
ok = True
m = re.search(rb"Linux version (6\.\S+)", img)
rel = m.group(1).decode() if m else None
print("built release :", rel)
print("stock release :", stock)
if not (rel or "").startswith("6.12.69-android16-6"):
    print("FAIL: release string does not start with 6.12.69-android16-6"); ok = False
elif rel != stock:
    print("NOTE: release differs from stock (CRC-bypassed modules ignore the SCM token)")

for needle, why in [
    (b"susfs", "SUSFS"),
    (b"nomount", "NoMount"),
    (b"baseband_guard", "Baseband Guard"),
    (b"me.weishu.kernelsu", "KernelSU package"),
    (want_hash, "KernelSU manager cert hash"),
]:
    c = img.count(needle)
    print(f"{why:30s} {'ok' if c else 'MISSING'} ({c} hits)")
    ok &= bool(c)

for other in (b"com.sukisu.nova", b"com.rifsxd.ksunext", b"com.sukisu.ultra", b"me.bmax.apatch"):
    if other in img:
        print("FAIL: foreign manager package present in Image:", other.decode()); ok = False
sys.exit(0 if ok else 1)
PY

say "4b. OnePlus vendor ashmem exports"
if [ -n "$SYMVERS" ]; then
  for sym in is_ashmem_file ashmem_area_name ashmem_area_size ashmem_area_vmfile; do
    grep -qE "[[:space:]]${sym}[[:space:]]" "$SYMVERS" && echo "ok: $sym exported" || bad "$sym not exported"
  done
else
  bad "no Module.symvers to verify ashmem exports"
fi

[ "$fail" = 0 ] && echo "ALL CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
