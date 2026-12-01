#!/usr/bin/env bash
# Post-build verification gate. Exits non-zero if ANY required option, LSM slot, manager certificate,
# ashmem export, stealth guarantee or root feature is missing from the final built kernel.
#   CONFIG_ONLY=1  only the checks that need the resolved .config (used before the long compile)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
source "$HERE/pins.env"
source "$HERE/scripts/lib.sh"
: "${KROOT:?}" "${OUT:?OUT = directory to copy reports into}" "${WORK:?}" "${LTO:=thin}"
RUST_MODE="${RUST_MODE:-auto}"
NOVA_PIN="$(nova_pin)"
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
REQ="$WORK/required.effective.txt"
required_config "$REQ"

say "1. every required option (config/required.txt + workflow switches)"
n=0
while IFS= read -r line; do
  line="${line%%#*}"; line="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"; [ -z "$line" ] && continue
  key="${line%%=*}"; val="${line#*=}"; n=$((n + 1))
  case "$val" in
    y) grep -qx "${key}=y" "$CFG" || bad "$key=y not in final config ($(grep -E "^(# )?${key}[= ]" "$CFG" || echo absent))" ;;
    n) grep -qE "^(# ${key} is not set|${key}=n)$" "$CFG" || ! grep -q "^${key}=" "$CFG" || bad "$key should be off but is $(grep "^${key}=" "$CFG")" ;;
    *) grep -qx "${key}=${val}" "$CFG" || bad "$key=$val not in final config ($(grep -E "^${key}=" "$CFG" || echo absent))" ;;
  esac
done < "$REQ"
echo "$n options checked"

say "2. LTO mode, Rust & TCP congestion control"
want="CONFIG_LTO_CLANG_$(echo "$LTO" | tr a-z A-Z)=y"
[ "$LTO" = none ] && want="CONFIG_LTO_NONE=y"
grep -qx "$want" "$CFG" && echo "ok: $want" || bad "$want not in final config ($(grep -E '^CONFIG_LTO' "$CFG" | tr '\n' ' '))"
if rust_kept; then
  grep -qx 'CONFIG_RUST=y' "$CFG" && echo "ok: CONFIG_RUST=y (Rust kept, LTO=$LTO)" || bad "Rust was supposed to be kept but CONFIG_RUST is off"
  grep -qx 'CONFIG_ASHMEM=y' "$CFG" || bad "ashmem off"
else
  grep -qx 'CONFIG_RUST=y' "$CFG" && bad "CONFIG_RUST=y although the C ashmem swap was applied" || echo "ok: Rust off (C ashmem driver, built-in C binder)"
fi
grep -E '^CONFIG_(GENDWARFKSYMS|GENKSYMS|MODVERSIONS|EXTENDED_MODVERSIONS|DEBUG_INFO_BTF|PAHOLE_HAS_LANG_EXCLUDE|RUST_INLINE_HELPERS|ANDROID_BINDER_IPC_RUST)=' "$CFG" || true
grep -E '^CONFIG_(TCP_CONG_BBR|DEFAULT_BBR|DEFAULT_TCP_CONG|DEFAULT_NET_SCH)' "$CFG" || true
if grep -qx 'CONFIG_TCP_CONG_BBR3=y' "$CFG"; then
  grep -qx 'CONFIG_DEFAULT_TCP_CONG="bbr3"' "$CFG" && echo 'ok: DEFAULT_TCP_CONG="bbr3"' || bad 'BBRv3 enabled but CONFIG_DEFAULT_TCP_CONG is not "bbr3"'
fi

say "3. LSM order and static slots"
lsm=$(sed -n 's/^CONFIG_LSM="\(.*\)"/\1/p' "$CFG")
echo "CONFIG_LSM=$lsm"
case ",$lsm," in *,baseband_guard,*) ;; *) bad "baseband_guard missing from CONFIG_LSM" ;; esac
case ",$lsm," in *,bpf,*) ;; *) bad "bpf missing from CONFIG_LSM" ;; esac
grep -q 'BBG_ENABLED' include/linux/lsm_count.h 2>/dev/null || grep -q 'BBG_ENABLED' common/include/linux/lsm_count.h || bad "BBG not counted in MAX_LSM_COUNT"

say "3b. /proc/config.gz filter (what the phone will show), run on the final config"
awk -f "$HERE/scripts/config_stealth.awk" "$CFG" > "$OUT/proc-config.expected.txt"
if grep -nE 'CONFIG_KSU|CONFIG_KPM|NOMOUNT|CONFIG_BBG|SUSFS|KernelSU|SukiSU|baseband' "$OUT/proc-config.expected.txt"; then
  bad "config_stealth.awk leaves root-related lines in the config"
else
  echo "ok: filtered config has no root-related line ($(wc -l < "$CFG") -> $(wc -l < "$OUT/proc-config.expected.txt") lines)"
fi

if [ "${CONFIG_ONLY:-0}" = 1 ]; then
  [ "$fail" = 0 ] && echo "CONFIG CHECKS PASSED" || { echo "CONFIG CHECKS FAILED"; exit 1; }
  exit 0
fi

say "4. Image contents: release string, Nova manager identity, embedded /proc/config.gz"
WANT_NTSYNC=0; [ "${WITH_NTSYNC:-true}" = true ] && WANT_NTSYNC=1
WANT_HIDE_ADB=0; [ "${WITH_HIDE_ADB:-true}" = true ] && WANT_HIDE_ADB=1
python3 -I - "$IMG" "$STOCK_RELEASE" "$NOVA_CERT_SHA256" "${NOVA_PIN:0:8}" "$WANT_NTSYNC" "$OUT/proc-config.embedded.txt" "$OUT/proc-config.expected.txt" "$STOCK_UTS_TIMESTAMP" "$WANT_HIDE_ADB" <<'PY' || fail=1
import gzip, re, sys
img = open(sys.argv[1], "rb").read()
stock, cert, short, want_ntsync, emb_out, expected, stock_ts, want_hide_adb = sys.argv[2:10]
ok = True
m = re.search(rb"Linux version (6\.\S+)", img)
rel = m.group(1).decode() if m else None
print("built release :", rel)
print("stock release :", stock)
if rel != stock:
    print("FAIL: built release string is not the stock release string"); ok = False
else:
    print("release string == stock        ok")
b = re.search(rb"Linux version 6\.[ -~]*", img)
banner = b.group(0).decode() if b else ""
print("banner        :", banner)
want_v = "#1 SMP PREEMPT " + stock_ts
if want_v.encode() in img:
    print("uname -v (stock-derived)       ok (" + want_v + ")")
else:
    print("FAIL: Image does not carry '" + want_v + "'"); ok = False
if "1970" in banner:
    print("FAIL: build banner still shows the 1970 placeholder date"); ok = False

needles = [
    (b"susfs", "SUSFS"),
    (b"nomount", "NoMount"),
    (b"baseband_guard", "Baseband Guard"),
    (b"com.sukisu.nova", "Nova manager package"),
    (cert.encode(), "Nova manager signature hash"),
]
if want_ntsync == "1":
    needles.append((b"ntsync", "NTSync"))
if want_hide_adb == "1":
    needles.append((b"jdwp-control", "ADB/JDWP socket hiding"))
for needle, why in needles:
    c = img.count(needle)
    print(f"{why:30s} {'ok' if c else 'MISSING'} ({c} hits)")
    ok &= bool(c)

c = img.count(short.encode() + b"@builtin")
print(f"{'Nova version string (pin)':30s} {'ok' if c else 'not found as a literal (informational)'} ({c} hits)")

for other in (b"me.weishu.kernelsu", b"com.rifsxd.ksunext", b"com.sukisu.ultra", b"me.bmax.apatch"):
    if other in img:
        print("FAIL: foreign manager package present in Image:", other.decode()); ok = False
for other in (
    b"4359c171f32543394cbc23ef908c4bb94cad7c8087002ba164c8230948c21549",   # public dummy.keystore
    b"56695cfa454a72060641830a5c64297aaf3f21f8d55db4a21f83d9ab5be0cd19",
    b"484fcba6e6c43b1fb09700633bf2fb4758f13cb0b2f4457b80d075084b26c588",
    b"b9ee6759de4794f954883458b722b97ae6527cb7709a051db9a2348c0eea1e42",
):
    if other in img:
        print("FAIL: foreign manager signature present in Image:", other[:12].decode()); ok = False

# The config the phone serves as /proc/config.gz sits between IKCFG_ST and IKCFG_ED.
i = img.find(b"IKCFG_ST"); j = img.find(b"IKCFG_ED", i + 8) if i >= 0 else -1
if i < 0 or j < 0:
    print("FAIL: embedded config (IKCFG) not found in Image"); ok = False
else:
    cfg = gzip.decompress(img[i + 8:j]).decode()
    open(emb_out, "w").write(cfg)
    leaks = [l for l in cfg.splitlines()
             if re.search(r"CONFIG_KSU|CONFIG_KPM|NOMOUNT|CONFIG_BBG|SUSFS|KernelSU|SukiSU|baseband", l)]
    if leaks:
        print(f"FAIL: embedded /proc/config.gz still shows {len(leaks)} root-related line(s):")
        for l in leaks[:10]:
            print("   ", l)
        ok = False
    else:
        print(f"embedded /proc/config.gz        ok ({len(cfg.splitlines())} lines, no root-related line)")
    exp = open(expected).read()
    if cfg == exp:
        print("embedded config == filtered final .config (byte-identical)")
    else:
        a, b = set(cfg.splitlines()), set(exp.splitlines())
        print(f"NOTE: embedded config differs from the filtered final .config in {len(a ^ b)} line(s) (informational)")
sys.exit(0 if ok else 1)
PY

say "4a. quiet kernel log (strings of silenced messages must be gone from the Image)"
if [ "${WITH_QUIET_EXTRA:-false}" = true ]; then
  for str in 'baseband_guard power by' 'NoMount: Loaded' 'NoMount: [DEBUG]'; do
    if grep -aqF "$str" "$IMG"; then bad "log string '$str' is still in the Image"; else echo "ok: '$str' not in the Image"; fi
  done
  grep -aqF 'ksu_preinit' "$IMG" && echo "ok: userspace log filter present" || bad "userspace log filter (hide list) not found in the Image"
else
  echo "skipped (WITH_QUIET_EXTRA=false)"
fi

say "4b. OnePlus vendor ashmem exports"
if [ -n "$SYMVERS" ]; then
  for sym in is_ashmem_file ashmem_area_name ashmem_area_size ashmem_area_vmfile; do
    grep -qE "[[:space:]]${sym}[[:space:]]" "$SYMVERS" && echo "ok: $sym exported" || bad "$sym not exported"
  done
else
  bad "no Module.symvers to verify ashmem exports"
fi

say "5. vmlinux BTF must not contain Rust type names (the kernel refuses to parse such BTF)"
VMLINUX=$(find -L bazel-bin/common/kernel_aarch64 -maxdepth 1 -name vmlinux 2>/dev/null | head -1)
BTF_FATAL=0; if rust_kept && [ "$LTO" != none ]; then BTF_FATAL=1; fi
if [ -n "$VMLINUX" ]; then
  python3 -I - "$VMLINUX" "$BTF_FATAL" <<'PY' || fail=1
import struct, sys
f = open(sys.argv[1], "rb")
eh = f.read(64)
if eh[:4] != b"\x7fELF" or eh[4] != 2:
    sys.exit("FAIL: vmlinux is not a 64-bit ELF")
shoff = struct.unpack_from("<Q", eh, 0x28)[0]
shentsize, shnum, shstrndx = struct.unpack_from("<HHH", eh, 0x3A)
f.seek(shoff); sh = f.read(shentsize * shnum)
def sec(i):
    name, _typ, _flags, _addr, off, size = struct.unpack_from("<IIQQQQ", sh, i * shentsize)
    return name, off, size
_, so, ss = sec(shstrndx)
f.seek(so); names = f.read(ss)
btf = None
for i in range(shnum):
    n, off, size = sec(i)
    if names[n:names.index(b"\0", n)] == b".BTF":
        f.seek(off); btf = f.read(size)
if btf is None:
    sys.exit("FAIL: vmlinux has no .BTF section")
magic, _ver, _flags, hdr_len, _toff, tlen, stroff, strlen = struct.unpack_from("<HBBIIIII", btf, 0)
if magic != 0xEB9F:
    sys.exit(f"FAIL: bad BTF magic {magic:#x}")
strs = btf[hdr_len + stroff: hdr_len + stroff + strlen].split(b"\0")
rusty = [s for s in strs if b"::" in s or b"<" in s or b"&" in s or s.startswith((b"*const ", b"*mut ", b"_RNv", b"_RIN"))]
print(f".BTF {len(btf)} bytes, types {tlen} bytes, {len(strs)} strings, Rust-looking names: {len(rusty)}")
if rusty:
    for s in rusty[:15]:
        print("   ", s[:100].decode(errors="replace"))
    if sys.argv[2] == "1":
        sys.exit("FAIL: Rust debug info leaked into BTF")
    print("NOTE: names above look unusual, but this build has no Rust + LTO mix (informational)")
    sys.exit(0)
print("ok: BTF is free of Rust names")
PY
else
  rust_kept && [ "$LTO" != none ] && bad "vmlinux not found, cannot prove BTF is clean for the Rust + LTO build" \
    || echo "vmlinux not in bazel-bin, BTF check skipped (not a Rust + LTO build)"
fi

[ "$fail" = 0 ] && echo "ALL CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
