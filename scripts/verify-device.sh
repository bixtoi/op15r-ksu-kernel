#!/system/bin/sh
# Post-flash on-device verification script for OnePlus 15R (run via `su -c sh verify-device.sh`).
set -u

echo "=== KERNEL ==="
cat /proc/version
echo "=== DEVICE ==="
echo "Model: $(getprop ro.product.model) | Build: $(getprop ro.build.display.id) | Slot: $(getprop ro.boot.slot_suffix)"
echo "=== FEATURES ==="
zcat /proc/config.gz 2>/dev/null | grep -E "^CONFIG_(LTO_CLANG_FULL|KSU=|KPM=|NOMOUNT=|BBG=|NTSYNC=|ASHMEM=|PREEMPT=|HZ=|DEFAULT_TCP_CONG=|MODULE_SIG_PROTECT=)"
echo "=== RUNTIME ==="
echo "LSM: $(cat /sys/kernel/security/lsm)"
echo "SELinux: $(getenforce)"
echo "Loaded modules: $(lsmod | wc -l)"
ls /dev/ashmem* /dev/ntsync 2>&1
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc vm.vfs_cache_pressure
echo "=== ERRORS IN DMESG ==="
dmesg | grep -iE 'Oops|BUG:|WARNING:|CFI|Kernel panic|rejected|failed to load|ashmem.*err|baseband_guard' | tail -n 20 || true
