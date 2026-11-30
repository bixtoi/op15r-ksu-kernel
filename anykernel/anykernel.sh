### AnyKernel3 Ramdisk Mod Script
## op15r-ksu-kernel - OnePlus 15R (CPH2767), GKI boot image (header v4, ramdisk in init_boot)

properties() { '
kernel.string=Official KernelSU ThinLTO kernel for OnePlus 15R (Linux 6.12.69, GKI android16)
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
BLOCK=boot;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

. tools/ak3-core.sh;

ui_print " ";
ui_print "Official KernelSU ThinLTO Kernel (OnePlus 15R / CPH2767)";
ui_print "Linux 6.12.69 - SUSFS, NoMount, BBG, Re-Kernel, NTSync, sched_ext, BBRv3";
ui_print "Manager: Official KernelSU (me.weishu.kernelsu)";
ui_print " ";

# Kernel lives in boot; ramdisk lives in init_boot and is left untouched.
split_boot;
flash_boot;
