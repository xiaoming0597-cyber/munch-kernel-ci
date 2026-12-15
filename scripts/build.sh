#!/usr/bin/env bash
# Prepare the defconfig, verify effective Kconfig, and compile the kernel.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/kernelsu.sh
. "$(dirname "${BASH_SOURCE[0]}")/kernelsu.sh"
# shellcheck source=scripts/patches.sh
. "$(dirname "${BASH_SOURCE[0]}")/patches.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
ARCH=${ARCH:-arm64}
OUT="${KERNEL_DIR}/out"

DEFCONFIG_PATH="${KERNEL_DIR}/arch/${ARCH}/configs/${KERNEL_CONFIG:-}"

# ------------------------------------------------------------- defconfig ---

prepare_defconfig() {
	group "Preparing defconfig"
	: "${KERNEL_CONFIG:?KERNEL_CONFIG must be set}"
	[ -f "$DEFCONFIG_PATH" ] \
		|| die "defconfig not found: arch/${ARCH}/configs/${KERNEL_CONFIG}
       Available: $(find "${KERNEL_DIR}/arch/${ARCH}/configs/" -maxdepth 2 -type f -exec basename {} \; 2>/dev/null | head -20 | tr '\n' ' ')"

	# A vendor tree's own .config, lifted from its shipped boot.img via the
	# embedded IKCONFIG blob, is the only base that is guaranteed to match the
	# module ABI of the stock vendor partition. Ported defconfigs silently drop
	# vendor-only switches, and on this device that means no display, no touch
	# and a kernel that dies before USB ever enumerates.
	if [ -n "${FULL_CONFIG:-}" ]; then
		local full="${FULL_CONFIG}"
		case "$full" in
			/*|?:/*) ;;
			*) full="${REPO_ROOT}/${full}" ;;
		esac
		[ -f "$full" ] || die "FULL_CONFIG not found: ${FULL_CONFIG}"
		# Strip CR: a config lifted on Windows is CRLF, kconfig's strstrip happens
		# to tolerate the trailing byte, but the resulting .config then differs
		# from the dump by one byte per line and every drift report reads as noise.
		tr -d '\r' < "$full" > "$DEFCONFIG_PATH" || die "cannot install FULL_CONFIG into ${DEFCONFIG_PATH}"
		info "base config taken from ${FULL_CONFIG} ($(grep -cE '^CONFIG_' "$full") enabled symbols)"
	fi

	cp "$DEFCONFIG_PATH" "${WORKSPACE}/defconfig.orig"

	local kver
	kver=$(kernel_version "$KERNEL_DIR" || echo "0.0")

	if [ "${KSU_VARIANT:-none}" != "none" ]; then
		kconf_enable "$DEFCONFIG_PATH" CONFIG_KSU
		ksu_hook_configs "${KSU_VARIANT}" "${KSU_HOOK_MODE:-auto}" "$DEFCONFIG_PATH" "$kver"

		if is_true "${ENABLE_SUSFS:-false}"; then
			susfs_defconfig "$DEFCONFIG_PATH"
		fi

		if is_true "${ENABLE_KPM:-false}"; then
			# patch_linux resolves symbols at runtime, so kallsyms must be complete.
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_KPM=y CONFIG_KALLSYMS=y CONFIG_KALLSYMS_ALL=y
		fi
	fi

	if is_true "${ENABLE_BBG:-false}"; then
		bbg_defconfig "$DEFCONFIG_PATH"
	fi

	if is_true "${ENABLE_LXC:-false}"; then
		lxc_defconfig "$DEFCONFIG_PATH"
	fi

	if is_true "${ENABLE_DOCKER:-false}"; then
		docker_defconfig "$DEFCONFIG_PATH"
	fi

	if is_true "${ENABLE_BBR:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_TCP_CONG_ADVANCED=y CONFIG_TCP_CONG_BBR=y CONFIG_DEFAULT_BBR=y
	fi

	if is_true "${ENABLE_ZRAM_OPTIMIZE:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_ZRAM=y CONFIG_ZSMALLOC=y CONFIG_CRYPTO_LZ4=y CONFIG_ZRAM_DEF_COMP_LZ4=y
	fi

	# Overlayfs backs KernelSU's module mounts and container storage drivers.
	if is_true "${ADD_OVERLAYFS_CONFIG:-false}"; then
		kconf_enable "$DEFCONFIG_PATH" CONFIG_OVERLAY_FS
	fi

	# Kept as a standalone switch for kernels that need kprobes for their own
	# reasons, independent of the hook mode.
	if is_true "${ADD_KPROBES_CONFIG:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_MODULES=y CONFIG_KPROBES=y CONFIG_HAVE_KPROBES=y CONFIG_KPROBE_EVENTS=y
	fi

	local lto=${LTO_MODE:-default}
	if is_true "${DISABLE_LTO:-false}" && [ "$lto" = "default" ]; then
		lto="none"
	fi
	case "$lto" in
		none)
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_LTO=n CONFIG_LTO_CLANG=n CONFIG_LTO_CLANG_FULL=n \
				CONFIG_LTO_CLANG_THIN=n CONFIG_THINLTO=n CONFIG_LTO_NONE=y ;;
		thin)
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_LTO_NONE=n CONFIG_LTO_CLANG_FULL=n \
				CONFIG_LTO=y CONFIG_LTO_CLANG=y CONFIG_LTO_CLANG_THIN=y CONFIG_THINLTO=y ;;
		full)
			kconf_set_many "$DEFCONFIG_PATH" \
				CONFIG_LTO_NONE=n CONFIG_LTO_CLANG_THIN=n CONFIG_THINLTO=n \
				CONFIG_LTO=y CONFIG_LTO_CLANG=y CONFIG_LTO_CLANG_FULL=y ;;
		default) ;;
	esac

	if is_true "${DISABLE_CC_WERROR:-false}"; then
		kconf_disable "$DEFCONFIG_PATH" CONFIG_CC_WERROR
	fi

	# Free-form extras: one CONFIG_x=y per line, or space separated.
	if [ -n "${EXTRA_DEFCONFIG:-}" ]; then
		local kv
		# shellcheck disable=SC2086
		for kv in $(printf '%s' "$EXTRA_DEFCONFIG" | tr '\n' ' '); do
			[ -n "$kv" ] || continue
			case "$kv" in
				*=*) kconf_set "$DEFCONFIG_PATH" "${kv%%=*}" "${kv#*=}" ;;
				*)   warn "ignoring malformed EXTRA_DEFCONFIG entry '${kv}' (want CONFIG_X=y)" ;;
			esac
		done
	fi

	# A stable LOCALVERSION keeps artifact names predictable. Without this the
	# tree appends "-dirty" or "-g<sha>" as soon as any patch touches a file.
	#
	# STOCK_LOCALVERSION overrides the label with the stock kernel's own
	# "-perf-g<hash>" suffix. That string is part of the module vermagic, and
	# while 4.19's same_magic() skips the version segment for modules that carry
	# CRCs, a module built with CONFIG_MODVERSIONS=n has no CRCs and then the
	# whole vermagic must match byte for byte. Impersonating the stock release
	# removes that failure mode entirely.
	if [ -n "${KERNEL_NAME:-}" ]; then
		local localversion="${KERNEL_NAME}"
		if [ -n "${STOCK_LOCALVERSION:-}" ]; then
			localversion="${STOCK_LOCALVERSION}"
		fi
		kconf_set "$DEFCONFIG_PATH" CONFIG_LOCALVERSION "\"-${localversion}\""
		kconf_disable "$DEFCONFIG_PATH" CONFIG_LOCALVERSION_AUTO
		if [ -f "${KERNEL_DIR}/scripts/setlocalversion" ]; then
			sed_i 's/-dirty//g' "${KERNEL_DIR}/scripts/setlocalversion"
		fi
	fi

	mkdir -p "${WORKSPACE}/diagnostics"
	diff -u "${WORKSPACE}/defconfig.orig" "$DEFCONFIG_PATH" >"${WORKSPACE}/diagnostics/defconfig.diff" || true
	info "defconfig changes:"
	sed -n '4,$p' "${WORKSPACE}/diagnostics/defconfig.diff" | sed 's/^/    /' || true
	endgroup
}

# ------------------------------------------------------- effective .config ---

# An `int`/`hex` Kconfig symbol that has no default in the Kconfig file ends up
# with an empty value in .config. The next `make` runs `conf --syncconfig`,
# which rejects that value and asks the user for it. A CI runner has no TTY, so
# conf_askvalue() -> xfgets() reads EOF forever and the build spins on
# "Error in reading or end of file." until the job hits its timeout -- no object
# file is ever produced. Detect that state right after `make defconfig` and
# fail fast with the offending symbol names instead of burning the whole
# timeout budget.
check_no_empty_config_values() {
	local dotconfig=$1
	[ -f "$dotconfig" ] || die "effective .config not found at ${dotconfig}"

	# An empty value shows up as `CONFIG_FOO=` with nothing after the '='.
	# String symbols keep their quotes (`CONFIG_FOO=""`), so they never match.
	local -a empties=()
	mapfile -t empties < <(grep -E '^CONFIG_[A-Za-z0-9_]+=$' "$dotconfig" | cut -d= -f1 || true)

	[ "${#empties[@]}" -eq 0 ] && return 0

	warn "effective .config has ${#empties[@]} symbol(s) with an empty value:"
	for s in "${empties[@]}"; do
		warn "  ${s}"
	done
	die "the symbols above have no default in the Kconfig file and were not set
   in the defconfig. 'make defconfig' leaves them empty, and the following
   'make' runs 'conf --syncconfig', which prompts for them. CI has no TTY, so
   conf reads EOF forever and the build hangs until the job times out.
   Fix: give each symbol an explicit value via EXTRA_DEFCONFIG in the config
   file (for example CONFIG_LITTLE_CPU_MASK=15), then re-run."
}

# Verify that critical Kconfig symbols actually survived `make <defconfig>`
# rather than being silently dropped by unmet dependencies.
verify_effective_config() {
	local dotconfig=$1
	[ -f "$dotconfig" ] || die "effective .config not found at ${dotconfig}"

	mkdir -p "${WORKSPACE}/diagnostics"
	cp "$dotconfig" "${WORKSPACE}/diagnostics/effective.config"

	local failures=0
	_req() {
		local sym=$1 reason=$2
		if ! kconf_is_enabled "$dotconfig" "$sym"; then
			warn "effective .config missing ${sym}=y (${reason})"
			failures=$((failures + 1))
		fi
	}

	# Symbols that must stay off because the corresponding vendor code cannot be
	# built against this tree at all; catching it here costs seconds instead of
	# killing the build in the middle of drivers/.
	_off() {
		local sym=$1 reason=$2 val
		val=$(kconf_get "$dotconfig" "$sym")
		if [ "$val" = "y" ] || [ "$val" = "m" ]; then
			warn "effective .config has ${sym}=${val} (${reason})"
			failures=$((failures + 1))
		fi
	}

	local sym
	for sym in ${MUST_BE_OFF:-}; do
		_off "$sym" "listed in MUST_BE_OFF"
	done

	if [ "${KSU_VARIANT:-none}" != "none" ]; then
		_req CONFIG_KSU "KSU_VARIANT=${KSU_VARIANT}"
	fi
	if is_true "${ENABLE_SUSFS:-false}"; then
		_req CONFIG_KSU_SUSFS "ENABLE_SUSFS=true"
	fi
	if is_true "${ENABLE_KPM:-false}"; then
		_req CONFIG_KPM "ENABLE_KPM=true"
		_req CONFIG_KALLSYMS_ALL "ENABLE_KPM=true"
	fi
	if is_true "${ENABLE_BBG:-false}"; then
		_req CONFIG_BBG "ENABLE_BBG=true"
	fi
	if is_true "${ADD_OVERLAYFS_CONFIG:-false}"; then
		_req CONFIG_OVERLAY_FS "ADD_OVERLAYFS_CONFIG=true"
	fi

	local need_lxc=false need_docker=false
	is_true "${ENABLE_LXC:-false}" && need_lxc=true
	is_true "${ENABLE_DOCKER:-false}" && need_docker=true

	if $need_lxc || $need_docker; then
		local sym
		local -a req_common=(
			CONFIG_NAMESPACES CONFIG_NET_NS CONFIG_PID_NS CONFIG_IPC_NS CONFIG_UTS_NS
			CONFIG_CGROUPS CONFIG_CGROUP_DEVICE CONFIG_CGROUP_FREEZER CONFIG_MEMCG
			CONFIG_BRIDGE CONFIG_VETH CONFIG_POSIX_MQUEUE CONFIG_SYSVIPC
		)
		for sym in "${req_common[@]}"; do
			_req "$sym" "container support (LXC/Docker)"
		done

		if kconf_is_enabled "$dotconfig" CONFIG_ANDROID_PARANOID_NETWORK; then
			warn "effective .config still has CONFIG_ANDROID_PARANOID_NETWORK=y (breaks container networking)"
			failures=$((failures + 1))
		fi

		if $need_lxc; then
			local -a req_lxc=(CONFIG_UNIX98_PTYS CONFIG_BLK_DEV_LOOP)
			for sym in "${req_lxc[@]}"; do
				_req "$sym" "ENABLE_LXC=true"
			done
			local opt_lxc=0
			for sym in CONFIG_USER_NS CONFIG_CHECKPOINT_RESTORE; do
				if kconf_is_enabled "$dotconfig" "$sym"; then
					opt_lxc=$((opt_lxc + 1))
				else
					warn "LXC optional symbol not enabled in .config: ${sym}"
				fi
			done
			ok "LXC config verified (${#req_common[@]}+${#req_lxc[@]} mandatory, ${opt_lxc}/2 optional)"
		fi

		if $need_docker; then
			local -a req_docker=(
				CONFIG_OVERLAY_FS CONFIG_BRIDGE_NETFILTER
				CONFIG_NETFILTER_XT_MATCH_ADDRTYPE CONFIG_NETFILTER_XT_MATCH_CONNTRACK
			)
			for sym in "${req_docker[@]}"; do
				_req "$sym" "ENABLE_DOCKER=true"
			done
			local opt_docker=0
			for sym in CONFIG_USER_NS CONFIG_IP_NF_NAT CONFIG_IP_NF_TARGET_MASQUERADE CONFIG_IP_VS CONFIG_NF_TABLES CONFIG_BLK_DEV_DM; do
				if kconf_is_enabled "$dotconfig" "$sym"; then
					opt_docker=$((opt_docker + 1))
				else
					warn "Docker optional symbol not enabled in .config: ${sym}"
				fi
			done
			ok "Docker config verified (${#req_common[@]}+${#req_docker[@]} mandatory, ${opt_docker}/6 optional)"
		fi
	fi

	[ "$failures" -eq 0 ] || die "${failures} Kconfig check(s) failed after defconfig expansion (a required symbol was dropped, or a forbidden one came back); see diagnostics/effective.config"
	ok "effective .config verified"
}

# Xiaomi's public OSS snapshot is not the tree the phone shipped with: several
# vendor drivers behind symbols the stock .config enables simply do not exist
# there, so `make defconfig` silently drops those symbols (unknown symbol) and
# the resulting kernel is missing hardware support the device needs at boot.
# report_config_drift() diffs the config we asked for against the one Kconfig
# produced and prints what went missing, so a build that is structurally
# incomplete is visible in the log *before* anyone flashes it.
report_config_drift() {
	local want=$1 have=$2 out="${WORKSPACE}/diagnostics/config-drift.txt"
	[ -f "$want" ] && [ -f "$have" ] || return 0

	python3 - "$want" "$have" "$out" <<'PY' || true
import re
import sys

want_path, have_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]

def parse(path):
    cfg = {}
    for line in open(path, encoding='utf-8', errors='replace'):
        line = line.strip()
        if line.startswith('CONFIG_') and '=' in line:
            key, val = line.split('=', 1)
            cfg[key] = val
        elif line.startswith('# CONFIG_') and line.endswith(' is not set'):
            cfg[line[2:-11].strip()] = 'n'
    return cfg

want, have = parse(want_path), parse(have_path)

# Toolchain and debug-metadata symbols legitimately differ between the build
# host that produced the stock .config and this runner.
IGNORE = (
    'CONFIG_CC_', 'CONFIG_GCC_', 'CONFIG_CLANG_', 'CONFIG_LD_', 'CONFIG_AS_',
    'CONFIG_LLD_', 'CONFIG_HAVE_', 'CONFIG_PAHOLE_', 'CONFIG_DEBUG_INFO',
    'CONFIG_LOCALVERSION', 'CONFIG_IKHEADERS', 'CONFIG_SYSTEM_TRUSTED',
    'CONFIG_SYSTEM_REVOCATION', 'CONFIG_MODULE_SIG_KEY',
)
VENDOR = re.compile(r'CONFIG_(HWCONF|FIRE_WATCHDOG|MI[A-Z0-9_]*|MIHW|XIAOMI|'
                    r'BOOTUP_RECLAIM|RWSEM_PRIO_AWARE|QCOM_[A-Z0-9_]*|'
                    r'MSM_[A-Z0-9_]*|TOUCHSCREEN_FTS|FINGERPRINT)')

missing, vendor = [], []
for key, val in want.items():
    if val not in ('y', 'm'):
        continue
    if key.startswith(IGNORE):
        continue
    if have.get(key) in ('y', 'm'):
        continue
    (vendor if VENDOR.match(key) else missing).append((key, val, have.get(key, 'absent')))

lines = []
lines.append(f'# wanted {sum(1 for v in want.values() if v in ("y","m"))} enabled symbols, '
             f'got {sum(1 for v in have.values() if v in ("y","m"))}')
lines.append(f'# {len(vendor)} vendor-driver symbol(s) dropped by this source tree')
for key, val, got in vendor:
    lines.append(f'- {key}={val}  -> {got}')
lines.append(f'# {len(missing)} other symbol(s) dropped')
for key, val, got in missing:
    lines.append(f'- {key}={val}  -> {got}')

with open(out_path, 'w', encoding='utf-8') as fh:
    fh.write('\n'.join(lines) + '\n')

print(f'  config drift: {len(vendor)} vendor-driver symbol(s), '
      f'{len(missing)} other(s); full list in diagnostics/config-drift.txt')
for key, val, got in vendor[:25]:
    print(f'    vendor: {key}={val} -> {got}')
if len(vendor) > 25:
    print(f'    ... {len(vendor) - 25} more vendor symbols')
for key, val, got in missing[:15]:
    print(f'    other:  {key}={val} -> {got}')
if len(missing) > 15:
    print(f'    ... {len(missing) - 15} more')
PY
}

# ----------------------------------------------------------------- build ---

declare -a MAKE_ARGS=()

build_make_args() {
	MAKE_ARGS=("O=out" "ARCH=${ARCH}")
	local cmd_str token
	for cmd_str in "${CUSTOM_CMDS:-}" "${EXTRA_CMDS:-}"; do
		[ -n "$cmd_str" ] || continue
		while IFS= read -r -d '' token; do
			[ -n "$token" ] && MAKE_ARGS+=("$token")
		done < <(python3 -c '
import shlex, sys
for tok in shlex.split(sys.argv[1]):
    sys.stdout.buffer.write(tok.encode("utf-8") + b"\0")
' "$cmd_str")
	done

	[ -n "${GCC_64:-}" ] && MAKE_ARGS+=("$GCC_64")
	[ -n "${GCC_32:-}" ] && MAKE_ARGS+=("$GCC_32")

	if is_true "${USE_LLVM:-false}"; then
		MAKE_ARGS+=("LLVM=1" "LLVM_IAS=1")
		if [ -z "${GCC_64:-}" ]; then
			case "$ARCH" in
				arm64) MAKE_ARGS+=("CROSS_COMPILE=aarch64-linux-gnu-") ;;
				arm)   MAKE_ARGS+=("CROSS_COMPILE=arm-linux-gnueabi-") ;;
				riscv) MAKE_ARGS+=("CROSS_COMPILE=riscv64-linux-gnu-") ;;
				x86_64) ;;
			esac
		fi
	elif ! is_true "${USE_GCC_COMPILER:-false}"; then
		# clang with an old binutils in the path needs LLVM_IAS=1.
		#
		# The top-level Makefile does:
		#   ifneq ($(LLVM_IAS),1)
		#   CLANG_FLAGS += -no-integrated-as
		# so without LLVM_IAS=1 clang writes assembly first and shells out to
		# $(CROSS_COMPILE)as. The AOSP GCC 4.9 prebuilts ship binutils 2.27,
		# which rejects the DWARF-5 style `.file "foo.c"` directive that clang
		# 14 emits, so arch/arm64/kernel/vdso fails with:
		#   vgettimeofday.s:3: Error: junk at end of line, first unrecognized
		#   character is `"'
		#   vgettimeofday.s:3: Error: file number less than one
		# Letting clang assemble its own output removes binutils from the path
		# entirely. clang 14's integrated assembler handles 4.19 arm64 asm.
		MAKE_ARGS+=("LLVM_IAS=1")
	fi
}

build_kernel() {
	group "Building kernel"
	# Normalize SUSFS 4.19 fsnotify fdinfo after patch application.
	python3 - "$KERNEL_DIR/fs/notify/fdinfo.c" <<'PY'
import sys
p=sys.argv[1]
s=open(p,encoding="utf-8").read()
start=s.find("static void inotify_fdinfo(")
if start >= 0:
    body="""static void inotify_fdinfo(struct seq_file *m, struct fsnotify_mark *mark, struct file *file)
{
	struct inotify_inode_mark *inode_mark;
	struct inode *inode;
	if (mark->connector->type != FSNOTIFY_OBJ_TYPE_INODE)
		return;
	inode_mark = container_of(mark, struct inotify_inode_mark, fsn_mark);
	inode = igrab(fsnotify_conn_inode(mark->connector));
	if (inode) {
		u32 mask = mark->mask & IN_ALL_EVENTS;
		seq_printf(m, "inotify wd:%x ino:%lx sdev:%x mask:%x ignored_mask:%x ",
			   inode_mark->wd, inode->i_ino, inode->i_sb->s_dev,
			   mask, mark->ignored_mask);
		show_mark_fhandle(m, inode);
		seq_putc(m, '\\n');
		iput(inode);
	}
}

void inotify_show_fdinfo(struct seq_file *m, struct file *f)
{
	show_fdinfo(m, f, inotify_fdinfo);
}
#endif\n#endif\n#endif\n#endif"""
    s=s[:start]+body+"\n"
    open(p,"w",encoding="utf-8").write(s)
PY
	[ -n "${CLANG_PATH:-}" ] && export PATH="${CLANG_PATH}:${PATH}"
	export KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-Github-Action}
	export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-kernelsu-action}

	# DISABLE_LTO is this action's boolean configuration switch, but several
	# Android kernel trees use the same Make variable for compiler flags (for
	# example, "-fno-lto"). Leaving our value in the environment makes a
	# non-LTO build invoke `clang ... false ...`. prepare_defconfig() has
	# already consumed it, so let Kbuild own the name from this point on.
	unset DISABLE_LTO

	# Custom manager signature, when the user builds their own manager APK.
	if [ -n "${KSU_EXPECTED_SIZE:-}" ] && [ -n "${KSU_EXPECTED_HASH:-}" ]; then
		export KSU_EXPECTED_SIZE KSU_EXPECTED_HASH
		info "using custom manager signature (size=${KSU_EXPECTED_SIZE})"
	fi

	build_make_args

	local base_cc="clang"
	if is_true "${USE_GCC_COMPILER:-false}"; then
		base_cc="${GCC_64_PREFIX:-}gcc"
	fi
	local cc="$base_cc"
	local ccache_active=false
	if ! is_true "${DRY_RUN:-false}" && is_true "${ENABLE_CCACHE:-true}" && command -v ccache >/dev/null 2>&1; then
		cc="ccache ${base_cc}"
		ccache_active=true
		export CCACHE_DIR="${CCACHE_DIR:-${WORKSPACE}/.ccache}"
		mkdir -p "$CCACHE_DIR"
		ccache -M "${CCACHE_MAXSIZE:-2G}" >/dev/null 2>&1 || true
		ccache -z >/dev/null 2>&1 || true
		info "ccache enabled (dir: ${CCACHE_DIR})"
	fi

	local jobs
	: "${KERNEL_CONFIG:?KERNEL_CONFIG must be set}"
	jobs=$(cpu_count)
	cd "$KERNEL_DIR"
	info "make -j${jobs} CC=${base_cc} ${MAKE_ARGS[*]} ${KERNEL_CONFIG}"
	make -j"$jobs" CC="$base_cc" "${MAKE_ARGS[@]}" defconfig KBUILD_DEFCONFIG="${KERNEL_CONFIG}" \
		|| die "defconfig generation failed"

	check_no_empty_config_values "${OUT}/.config"

	verify_effective_config "${OUT}/.config"

	report_config_drift "${WORKSPACE}/defconfig.orig" "${OUT}/.config"

	if is_true "${DRY_RUN:-false}"; then
		ok "dry-run complete: patches and effective .config verified; skipping compilation"
		summary "| Mode | dry-run (patches & \`.config\` verified) |"
		endgroup
		return 0
	fi

	info "make -j${jobs} CC=${cc} ${MAKE_ARGS[*]}"

	# Vendor 4.19 trees fail one translation unit at a time, and each CI run is
	# ~20 minutes of wall clock, so a strict "stop at the first error" policy
	# makes a clang-cleanup pass cost one push per file. With KEEP_GOING the
	# compiler walks the rest of the tree and we get the complete list in a
	# single run; the build still fails, it just fails informatively.
	local keep_args=()
	if is_true "${KEEP_GOING:-false}"; then
		keep_args=("-k")
		info "keep-going enabled: make continues past the first failing file"
	fi

	BUILD_LOG="${WORKSPACE}/build.log"
	export BUILD_LOG

	if make -j"$jobs" CC="$cc" "${MAKE_ARGS[@]}" "${keep_args[@]}" 2>&1 | tee "$BUILD_LOG"; then
		:
	else
		summarize_build_errors
		die "kernel build failed"
	fi

	if $ccache_active; then
		info "ccache statistics:"
		ccache -s || true
	fi

	endgroup
}

# Collapse the compiler log into the list of files that actually failed, so a
# keep-going run can be turned into a to-do list without scrolling 20k lines.
# Prints the object that make choked on plus the first diagnostics for it, which
# is enough to tell a missing include from a genuine API mismatch.
summarize_build_errors() {
	local log="${BUILD_LOG:-}"
	[ -f "$log" ] || return 0

	group "Build error summary"

	local -a objects=()
	local line
	while IFS= read -r line; do
		objects+=("$line")
	done < <(grep -oE '\[[^]]*Makefile[^]]*: [^]]*\] Error [0-9]+' "$log" \
		| sed -E 's/.*: ([^]]*)\] Error [0-9]+/\1/' | sort -u)

	if [ ${#objects[@]} -eq 0 ]; then
		warn "no per-object failure markers found; the failure is in a link or helper step"
	else
		summary "| Failed objects | ${#objects[@]} |"
		local o
		for o in "${objects[@]}"; do
			printf '    - %s\n' "$o"
		done
	fi

	local -a diags=()
	while IFS= read -r line; do
		diags+=("$line")
	done < <(grep -E '(error|fatal error): ' "$log" | sed -E 's/^\.\.\///' | sort -u | head -n 60)

	if [ ${#diags[@]} -gt 0 ]; then
		echo "  first diagnostics:"
		local d
		for d in "${diags[@]}"; do
			printf '    %s\n' "$d"
		done
	fi

	# The single most common cause in these vendor trees: a backport that uses
	# an encoder/helper without pulling in its header. Flag it loudly so the fix
	# is one include instead of a bisect.
	if grep -qE "implicit declaration of function '[a-z0-9_]+'|use of undeclared identifier '[A-Z0-9_]+'" "$log"; then
		warn "looks like missing #include(s) rather than a real code defect -- check the files above against their headers"
	fi

	if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -f "${GITHUB_STEP_SUMMARY}" ]; then
		{
			echo "### Build failure summary"
			echo
			echo '```'
			printf '%s\n' "${diags[@]:-no diagnostics captured}"
			echo '```'
		} >>"$GITHUB_STEP_SUMMARY" || true
	fi

	endgroup
}

# --------------------------------------------------------------- verify ---
check_output() {
	if is_true "${DRY_RUN:-false}"; then
		info "dry-run mode active; skipping build output verification"
		return 0
	fi

	group "Checking build output"
	local boot="${OUT}/arch/${ARCH}/boot"
	local image="${boot}/${KERNEL_IMAGE_NAME}"

	[ -f "$image" ] || die "expected kernel image not found: ${image}
       Built files: $(find "$boot" -maxdepth 1 -mindepth 1 -exec basename {} \; 2>/dev/null | tr '\n' ' ')
       Check that KERNEL_IMAGE_NAME matches what your kernel produces."

	ok "kernel image: ${KERNEL_IMAGE_NAME} ($(du -h "$image" | cut -f1))"
	export_env CHECK_FILE_IS_OK true

	# A tree can carry techpack/display and still build none of it. The display
	# stack is pulled in by techpack/display/config/konadisp.conf, which
	# *exports* CONFIG_DRM_MSM=y into make instead of declaring a Kconfig
	# symbol, and that include is gated on the CONFIG_ARCH_KONA make variable.
	# When the gate misses, vmlinux still links -- nothing else in the tree
	# references dsi_display_*, only Xiaomi's own drm_sysfs.c does -- and the
	# result is a kernel with no display driver: the phone boots to a black
	# screen and never enumerates USB, which on the bench is indistinguishable
	# from a bootloader failure. Fail here, where the cause is visible.
	if is_true "${REQUIRE_DISPLAY_TECHPACK:-false}" &&
	   [ -d "${KERNEL_DIR}/techpack/display" ]; then
		local disp="${OUT}/techpack/display/msm/built-in.a"
		if [ ! -f "$disp" ]; then
			die "techpack/display is present in the tree but built nothing:
       ${disp} is missing. techpack/display/config/konadisp.conf exports
       CONFIG_DRM_MSM=y and is only included when the CONFIG_ARCH_KONA make
       variable is y, so check that the effective .config kept
       CONFIG_ARCH_KONA=y (see diagnostics/config-drift.txt)."
		fi
		ok "techpack display builtin: $(du -h "$disp" | cut -f1)"
	fi

	if is_true "${NEED_DTBO:-false}"; then
		[ -f "${boot}/dtbo.img" ] || die "NEED_DTBO=true but ${boot}/dtbo.img was not produced"
		export_env CHECK_DTBO_IS_OK true
		ok "dtbo.img present"
	fi

	# KPM rewrites the image in place, so it has to happen after the build and
	# before packaging.
	if is_true "${ENABLE_KPM:-false}"; then
		kpm_patch_image "$image"
	fi

	# Record the version string the kernel actually reports.
	if [ -f "${OUT}/include/generated/utsrelease.h" ]; then
		local rel
		rel=$(sed -nE 's/.*UTS_RELEASE[[:space:]]+"([^"]+)".*/\1/p' "${OUT}/include/generated/utsrelease.h")
		export_env KERNEL_RELEASE "$rel"
		ok "kernel release: ${rel}"
		summary "| Kernel release | \`${rel}\` |"
	fi
	endgroup
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		defconfig) prepare_defconfig ;;
		compile)   build_kernel ;;
		check)     check_output ;;
		all)       prepare_defconfig; build_kernel; check_output ;;
		*) die "unknown build step '$1'" ;;
	esac
fi

