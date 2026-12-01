#!/system/bin/sh
# Post-flash on-device check for the OnePlus 15R (run as root: su -c sh verify-device.sh).
set -u

echo "=== KERNEL ==="
cat /proc/version
echo "uname -r: $(uname -r)   uname -v: $(uname -v)"
echo "(both must equal the first line above; if not, a module is still spoofing uname at runtime)"
echo "=== DEVICE ==="
echo "Model: $(getprop ro.product.model) | Build: $(getprop ro.build.display.id) | Slot: $(getprop ro.boot.slot_suffix)"
echo "=== ROOT ==="
KSUD=/data/adb/ksud; [ -x "$KSUD" ] || KSUD=ksud
"$KSUD" -V 2>/dev/null || echo "ksud not installed yet (install the SukiSU Nova manager APK shipped with this kernel)"
pm list packages 2>/dev/null | grep -E 'com.sukisu.nova|me.weishu.kernelsu' || true
echo "=== /proc/config.gz ==="
CFG=$(zcat /proc/config.gz 2>/dev/null)
echo "$CFG" | grep -E '^CONFIG_(LTO_CLANG_(FULL|THIN)|LTO_NONE|RUST|AUTOFDO_CLANG|NTSYNC|ASHMEM|PREEMPT|HZ|DEFAULT_TCP_CONG|DEFAULT_NET_SCH|MODULE_SIG_PROTECT)='
LEAKS=$(echo "$CFG" | grep -cE 'CONFIG_KSU|CONFIG_KPM|NOMOUNT|CONFIG_BBG|SUSFS|KernelSU|SukiSU|baseband')
echo "root-related lines visible in /proc/config.gz: $LEAKS (must be 0)"
echo "=== RUNTIME ==="
echo "LSM: $(cat /sys/kernel/security/lsm)"
echo "SELinux: $(getenforce)"
echo "Loaded modules: $(lsmod | wc -l) (stock build on this phone: about 684)"
echo "BTF: $(ls -la /sys/kernel/btf/vmlinux 2>&1)"
ls -la /dev/ashmem* /dev/ntsync 2>&1
lsmod | grep -E '^(rust_binder|zram) ' || true
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc vm.vfs_cache_pressure
echo "=== ERRORS IN DMESG ==="
dmesg | grep -iE 'Oops|BUG:|WARNING:|CFI failure|Kernel panic|disagrees about version|Unknown symbol|failed to load|BTF.*(fail|invalid|error)|ashmem.*err' | tail -n 25 || true
