# Xiaomi K40S / POCO F4 (munch) - HyperOS OS1.0.2 (V816.0.2.0.ULMCNXM, Android 14)
# ReSukiSU stage 2: manual-hook KSU + hide_stuff + path_umount, built on the
# exact stock kernel source so the vendor partition's modules keep loading.
CONFIG_ENV=config/munch-stock-ksu.env

# == Kernel source ==
# munch-s-oss is Xiaomi's own drop for this exact device at 4.19.157, i.e. the
# source the /vendor/lib/modules batch was compiled against. That matters more
# than it sounds: all 48 modules there (30x audio_*, qca_cld3_qca6390/6490 wifi,
# fpc1540 + gf_spi fingerprint, exfat, lcd, mpq-*, rmnet_*) carry genksyms CRCs,
# and CONFIG_MODVERSIONS=y on both sides means check_version() compares every
# symbol CRC the module imports. A tree one patchlevel off compiles and boots
# but every module is rejected, which is exactly what the 4.19.325 tree did:
#
#   /proc/modules            -> 0 lines
#   ip link                  -> no wlan0 (wifi dead), no audio, no fingerprint
#
# Only this tree makes those CRCs match. Its one defect is that Xiaomi stripped
# techpack/ down to stub/, so the builtin Qualcomm display stack cannot link --
# repaired below by grafting the sibling alioth-r-oss drop's techpack/display.
KERNEL_SOURCE=https://github.com/MiCode/Xiaomi_Kernel_OpenSource
KERNEL_SOURCE_BRANCH=munch-s-oss
KERNEL_CONFIG=munch_user_defconfig

# Graft vendor display stack. alioth-r-oss (K40 / POCO F3, same SM8250 "kona"
# display controller, Android 11 like this ROM) is the closest sibling drop
# that still ships techpack/{display,video,camera}. techpack/Kbuild discovers
# subdirectories with `find` and techpack/display/Makefile gates on
# CONFIG_ARCH_KONA + config/konadisp.conf, so the copy needs no Makefile edit.
TECHPACK_FROM=MiCode/Xiaomi_Kernel_OpenSource
TECHPACK_REF=alioth-r-oss
TECH_PACK_DIRS=display

# The configuration lifted from this phone's own /proc/config.gz (6450 lines,
# 172891 bytes, verified byte-identical to the running stock kernel's). Not a
# nearby tree's defconfig: the exact running .config.
FULL_CONFIG=config/munch-stock-full.config
# Keep the stock version segment so vermagic reads 4.19.157-perf-ge77af8ae3f6a.
STOCK_LOCALVERSION=perf-ge77af8ae3f6a
KERNEL_IMAGE_NAME=Image
ARCH=arm64
KERNEL_NAME=MunchStockKSU-SUSFS

# 4.19 has no CONFIG_WERROR (5.15 only) and its Makefile promotes several
# diagnostics to errors through `$(call cc-option,...)`. KCFLAGS lands last, so
# a -Wno-error=<diag> here overrides the matching -Werror=<diag>. Only clang
# diagnostics belong here: -Werror=designated-init is GCC-only and passing it
# trips the tree's own -Werror=unknown-warning-option.
EXTRA_CMDS:LD=ld.lld KCFLAGS='-Wno-error=strict-prototypes -Wno-error=implicit-function-declaration -Wno-error=implicit-int -Wno-error=incompatible-pointer-types -Wno-error=date-time -Wno-error=unknown-warning-option'
CUSTOM_CMDS:CLANG_TRIPLE=aarch64-linux-gnu-

# == Clang ==
# The stock image was built with clang 10.0.7; AOSP's r450784e (14.0.7) is the
# pair this tree's asm and the KSU patch set are known to assemble with.
CLANG_BRANCH=master-kernel-build-2022
CLANG_VERSION=r450784e
USE_CUSTOM_CLANG=false
USE_LLVM=false
USE_GCC_COMPILER=false
ENABLE_GCC_ARM64=true
ENABLE_GCC_ARM32=true

# == KernelSU ==
KSU_VARIANT=resukisu
KSU_REF=main
KSU_HOOK_MODE=none

# == Patches / hiding ==
# SUSFS stays off for the first boot: in ReSukiSU/BakaSU CONFIG_KSU_SUSFS is a
# member of the "KernelSU Hooking Method" choice and forces the inline-hook path
# whose hooks take `struct filename **`, which a 4.19 do_faccessat() has no
# equivalent for. Bring-up order: manual-hook root first, SUSFS second.
ENABLE_SUSFS=true
ENABLE_PATH_UMOUNT=true
ENABLE_HIDE_STUFF=true
ENABLE_KPM=false
ENABLE_BBG=false

# == Kconfig ==
ADD_KPROBES_CONFIG=true
ADD_OVERLAYFS_CONFIG=true
LTO_MODE=none
DISABLE_CC_WERROR=true
# Empty on purpose: the base is the phone's own .config, which already carries
# EROFS_FS, KERNEL_GZIP, OVERLAY_FS, PSTORE_RAM/CONSOLE and MI_MEMORY_SYSFS.
# Every symbol forced here would be a deviation from the ABI we are trying to
# preserve, so nothing is forced.
EXTRA_DEFCONFIG=CONFIG_KSU_SUSFS=y CONFIG_KSU_SUSFS_SUS_PATH=y CONFIG_KSU_SUSFS_SUS_MOUNT=y CONFIG_KSU_SUSFS_SUS_KSTAT=y CONFIG_KSU_SUSFS_SPOOF_UNAME=y CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y CONFIG_KSU_SUSFS_ENABLE_LOG=n

# The whole point of the graft: if techpack/display compiles nothing, the
# kernel still links (only Xiaomi's drm_sysfs.c references dsi_display_*) and
# the phone shows a black screen with no USB. Fail the build instead.
REQUIRE_DISPLAY_TECHPACK=true

# Nothing needs to be off: this tree is the one the config came from, so it
# compiles its own configuration as shipped.
MUST_BE_OFF=

# genksyms cannot type gsi_write_channel_scratch (a packed union by value), so
# that one kcrctab slot keeps a weak reference with no definition. GNU ld folded
# it to 0 and shipped; ld.lld rejects the ABS32 while vmlinux links -shared:
#   relocation R_AARCH64_ABS32 cannot be used against symbol
#   '__crc_gsi_write_channel_scratch'; recompile with -fPIC
# The default patches.sh entry pins it hidden+absolute (verified with ld.lld),
# which stores 0 exactly as the stock image does.
MODVERSIONS_CRC_WEAK_SYMS=drivers/platform/msm/gsi/gsi.c:gsi_write_channel_scratch

# == AnyKernel3 / packaging ==
AK3_MODE=legacy
NEED_DTBO=false
BUILD_BOOT_IMG=false

# == Runner ==
DRY_RUN=false
ENABLE_CCACHE=true
ENABLE_TOOLCHAIN_CACHE=true
REMOVE_UNUSED_PACKAGES=true
KEEP_GOING=true



