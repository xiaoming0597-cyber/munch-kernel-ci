#!/usr/bin/env bash
# Kernel source patching: SUSFS, path_umount backport, hide_stuff, manual hooks,
# Baseband-guard, LXC & Docker cgroup compatibility, and custom patch queues.
#
# Everything here is idempotent and version-aware. Each step is skipped with a
# clear message when it is unnecessary (feature already present) rather than
# failing, because these trees are frequently already partially patched.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must point at the kernel source tree}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
# Resolved from this file's location, not $PWD -- several helpers below run
# with the working directory changed into the kernel tree.
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# ====================================================================== SUSFS

# susfs_branch_for KVER -- map a kernel version onto a susfs4ksu branch.
#
# susfs4ksu is branched per kernel version. The GKI branches are named after
# the Android release they ship with; where a kernel version spans two Android
# releases (5.10 -> android12/android13, 5.15 -> android13/android14) we pick
# the older, which is the one the vast majority of trees are based on.
# Override with SUSFS_BRANCH when that guess is wrong.
susfs_branch_for() {
	case "$1" in
		4.9)  echo "kernel-4.9" ;;
		4.14) echo "kernel-4.14" ;;
		4.19) echo "kernel-4.19" ;;
		5.4)  echo "kernel-5.4" ;;
		5.10) echo "gki-android12-5.10" ;;
		5.15) echo "gki-android13-5.15" ;;
		6.1)  echo "gki-android14-6.1" ;;
		6.6)  echo "gki-android15-6.6" ;;
		6.12) echo "gki-android16-6.12" ;;
		*)    echo "" ;;
	esac
}

susfs_apply() {
	local repo=${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}
	local branch=${SUSFS_BRANCH:-auto}
	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version from ${KERNEL_DIR}/Makefile"

	group "Applying SUSFS"

	if [ "$branch" = "auto" ]; then
		branch=$(susfs_branch_for "$kver")
		[ -n "$branch" ] || die "no susfs4ksu branch is known for kernel ${kver}; set SUSFS_BRANCH explicitly.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"
		info "kernel ${kver} -> susfs branch '${branch}'"
	fi

	ref_exists "$repo" "$branch" \
		|| die "susfs4ksu has no branch '${branch}'.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"

	local susfs_dir="${WORKSPACE}/susfs4ksu"
	git_clone_ref "$repo" "$branch" "$susfs_dir"

	local kp="${susfs_dir}/kernel_patches"
	[ -d "$kp" ] || die "unexpected susfs4ksu layout: ${kp} missing"

	# 1. Drop in the SUSFS sources. The non-GKI branches carry sus_su.c too.
	info "copying SUSFS sources into the kernel tree"
	cp -v "${kp}/fs/"*.c              "${KERNEL_DIR}/fs/"            2>/dev/null || true
	cp -v "${kp}/include/linux/"*.h   "${KERNEL_DIR}/include/linux/" 2>/dev/null || true

	# 2. Patch the kernel itself.
	local kernel_patch="${kp}/50_add_susfs_in_${branch}.patch"
	[ -f "$kernel_patch" ] || {
		# Fall back to whatever 50_* patch the branch actually ships.
		kernel_patch=$(find "$kp" -maxdepth 1 -name '50_add_susfs_in_*.patch' | head -n1)
	}
	[ -n "$kernel_patch" ] && [ -f "$kernel_patch" ] \
		|| die "no 50_add_susfs_in_*.patch found in ${kp}"

	# 2a. Tree-specific handling of include/linux/sched.h.
	#
	#     The upstream susfs4ksu hunks for include/linux/sched.h are written
	#     against the MIUI 4.19 task_struct KABI layout, where
	#     ANDROID_KABI_RESERVE(7) sits inside a nested #else/#endif pair and
	#     ANDROID_KABI_RESERVE(8) is directly followed by
	#     randomized_struct_fields_end.  The LOS-Munch (LineageOS) tree has a
	#     flat layout with extra members in between, so those hunks can never
	#     match -- and upstream hunk #1 would additionally misalign the
	#     __GENKSYMS versus non-__GENKSYMS member offsets, which breaks the
	#     KABI contract.
	#
	#     We therefore drop include/linux/sched.h from the upstream patch and
	#     create the two SUSFS fields ourselves.  The field names are identical
	#     to upstream, so every reference in the rest of the patch resolves
	#     unchanged and every pre-existing task_struct member keeps its exact
	#     offset.
	local sched_filtered="${WORKSPACE}/50_add_susfs_in_${branch}.no-sched.patch"
	awk '/^diff --git /{ skip = ($0 ~ /a\/include\/linux\/sched\.h b\/include\/linux\/sched\.h/) } !skip{print}' \
		"$kernel_patch" > "$sched_filtered"
	kernel_patch="$sched_filtered"

	# 2b. Recreate the task_struct fields that upstream would have created.
	local sched_h="${KERNEL_DIR}/include/linux/sched.h"
	if [ -f "$sched_h" ] && ! grep -q 'susfs_task_state' "$sched_h"; then
		local sched_tmp="${sched_h}.susfs.tmp"
		awk '{
			if ($0 == "\trandomized_struct_fields_end") {
				print "#if defined(CONFIG_KSU_SUSFS)"
				print "\tu64 susfs_task_state;"
				print "\tu64 susfs_last_fake_mnt_id;"
				print "#endif"
			}
			print
		}' "$sched_h" > "$sched_tmp" && mv "$sched_tmp" "$sched_h" \
			&& ok "added susfs_task_state / susfs_last_fake_mnt_id to task_struct"
	fi
	( cd "$KERNEL_DIR" && apply_patch "$kernel_patch" 1 ) \
		|| die "the SUSFS kernel patch did not apply cleanly.
       This usually means SUSFS_BRANCH does not match your kernel. Detected
       kernel ${kver}, used branch '${branch}'."

	# 3. Patch the KernelSU side -- but only when the variant does not already
	#    ship SUSFS support. SukiSU-Nova's 'builtin' branch, for instance,
	#    declares CONFIG_KSU_SUSFS itself; applying the patch on top conflicts.
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
	local ksu_patch="${kp}/KernelSU/10_enable_susfs_for_ksu.patch"

	if susfs_is_bundled; then
		info "${KSU_NAME:-the selected variant} already bundles SUSFS at ref '${KSU_REF_RESOLVED:-}'; skipping 10_enable_susfs_for_ksu.patch"
	elif [ ! -d "$ksu_dir" ]; then
		warn "KernelSU directory ${ksu_dir} not found; skipping the KernelSU-side SUSFS patch"
	elif [ ! -f "$ksu_patch" ]; then
		warn "branch ${branch} ships no KernelSU/10_enable_susfs_for_ksu.patch; skipping"
	else
		( cd "$ksu_dir" && apply_patch "$ksu_patch" 1 ) || {
			warn "the KernelSU-side SUSFS patch did not apply."
			warn "susfs4ksu's non-GKI branches were last updated in early 2025 and still"
			warn "target the old flat KernelSU layout; modern forks have since moved to a"
			warn "modular kernel/ tree. Try a variant/ref whose layout matches, or a fork"
			warn "that bundles SUSFS itself (e.g. KSU_VARIANT=sukisu-nova KSU_REF=builtin)."
			die "SUSFS integration failed"
		}
	fi

	# Record the SUSFS version for the build summary.
	local sv
	sv=$(sed -nE 's/.*SUSFS_VERSION[[:space:]]+"([^"]+)".*/\1/p' \
		"${KERNEL_DIR}/include/linux/susfs.h" 2>/dev/null | head -n1)
	export_env SUSFS_VERSION "${sv:-unknown}"
	export_env SUSFS_BRANCH_RESOLVED "$branch"
	ok "SUSFS ${sv:-?} applied from branch ${branch}"
	summary "| SUSFS | \`${sv:-unknown}\` (branch \`${branch}\`) |"
	endgroup
}

# Does the selected variant+ref already contain SUSFS?
susfs_is_bundled() {
	local bundled=${KSU_SUSFS_BUNDLED_REFS:--} ref=${KSU_REF_RESOLVED:-}
	if [ "$bundled" != "-" ]; then
		local r
		for r in $bundled; do
			[ "$r" = "$ref" ] && return 0
		done
	fi
	# Fall back to inspecting the tree, which is authoritative even for
	# variants whose registry lists '-' (custom branches/forks).
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
	[ -d "$ksu_dir" ] && grep -rqsE 'CONFIG_KSU_SUSFS|^[[:space:]]*config[[:space:]]+KSU_SUSFS' \
		"${ksu_dir}/kernel/Kconfig" "${ksu_dir}/Kconfig" 2>/dev/null
}

susfs_defconfig() {
	local defconfig=$1
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"

	# Discover boolean/tristate KSU_SUSFS_* symbols directly from the patched
	# Kconfig files, skipping string/int/hex options so we never emit `=y` for
	# non-boolean settings.
	local syms
	syms=$(python3 - "$ksu_dir" "${KERNEL_DIR}/fs/Kconfig" "${KERNEL_DIR}/drivers/kernelsu" <<'PY'
import os, re, sys

files = []
for p in sys.argv[1:]:
    if os.path.isfile(p):
        files.append(p)
    elif os.path.isdir(p):
        for root, _, names in os.walk(p):
            for n in names:
                if n.startswith("Kconfig"):
                    files.append(os.path.join(root, n))

sym_re = re.compile(r'^\s*(?:menu)?config\s+(KSU_SUSFS[A-Z0-9_]*)\b')
type_re = re.compile(r'^\s*(bool|tristate|def_bool|def_tristate|string|int|hex)\b')
top_re = re.compile(r'^\s*(menuconfig|config|menu|endmenu|choice|endchoice|if|endif|source|comment)\b')

found = {}
for path in files:
    try:
        with open(path, 'r', encoding='utf-8', errors='ignore') as f:
            lines = f.readlines()
    except OSError:
        continue
    cur = None
    cur_type = 'bool'
    for line in lines:
        m = sym_re.match(line)
        if m:
            if cur is not None:
                found.setdefault(cur, cur_type)
            cur = m.group(1)
            cur_type = 'bool'
            continue
        if cur is not None:
            if top_re.match(line):
                found.setdefault(cur, cur_type)
                cur = None
                continue
            tm = type_re.match(line)
            if tm:
                cur_type = tm.group(1)
    if cur is not None:
        found.setdefault(cur, cur_type)

for k in sorted(found):
    if found[k] in ('bool', 'tristate', 'def_bool', 'def_tristate'):
        print(k)
PY
)

	if [ -z "$syms" ]; then
		warn "found no KSU_SUSFS_* Kconfig symbols to enable."
		warn "This is expected when the variant bundles SUSFS itself and exposes"
		warn "no per-feature switches (BakaSU/ReSukiSU keep them behind one option)."
		return 0
	fi

	local s enabled=0
	for s in $syms; do
		case "$s" in
			# KSU_SUSFS is NOT a feature switch in BakaSU/ReSukiSU: it lives
			# inside the "KernelSU Hooking Method" choice, alongside
			# KSU_MANUAL_HOOK and KSU_TRACEPOINT_HOOK. Writing it here would
			# silently override CONFIG_KSU_MANUAL_HOOK (the choice keeps only
			# one member) and pull the build into the SUSFS inline-hook path,
			# which then demands struct-filename hooks that a 4.19 tree cannot
			# provide and dies in tools/inline_hook_check.mk.
			# The actual SUSFS feature switches are the KSU_SUSFS_* children
			# below, and those are what we must enable.
			KSU_SUSFS)
				debug "skipping CONFIG_KSU_SUSFS (hook-method choice member, not a feature switch)" ;;
			# sus_su is the legacy in-kernel su backend, superseded by the
			# manager; overlayfs hiding conflicts with magic mount. Both are
			# off in the reference builds.
			KSU_SUSFS_SUS_SU | KSU_SUSFS_SUS_OVERLAYFS)
				kconf_disable "$defconfig" "CONFIG_${s}" ;;
			KSU_SUSFS_ENABLE_LOG)
				if is_true "${SUSFS_DISABLE_LOG:-false}"; then
					kconf_disable "$defconfig" "CONFIG_${s}"
				else
					kconf_enable "$defconfig" "CONFIG_${s}"
					enabled=$((enabled + 1))
				fi ;;
			*)
				kconf_enable "$defconfig" "CONFIG_${s}"; enabled=$((enabled + 1)) ;;
		esac
	done
	ok "enabled ${enabled} SUSFS options discovered from Kconfig"
	debug "SUSFS symbols: $(printf '%s' "$syms" | tr '\n' ' ')"
}

# =============================================================== path_umount

# path_umount() landed upstream in Linux 5.9. KernelSU uses it to unmount its
# own overlays before handing control to an app that is checking for root, so
# on older trees it has to be backported or module unmounting silently no-ops.
path_umount_apply() {
	local ns="${KERNEL_DIR}/fs/namespace.c"
	local internal_h="${KERNEL_DIR}/fs/internal.h"
	group "Backporting path_umount()"

	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version"

	if ver_ge "$kver" "5.9"; then
		info "kernel ${kver} already provides path_umount() upstream; nothing to do"
		endgroup; return 0
	fi
	[ -f "$ns" ] || die "fs/namespace.c not found"

	if grep -q '^int path_umount\|^static int path_umount' "$ns"; then
		info "path_umount() is already present in fs/namespace.c; nothing to do"
	else
		local anchor='Now umount can handle mount points as well as block devices'
		grep -q "$anchor" "$ns" \
			|| die "could not find the insertion point in fs/namespace.c; patch this kernel manually"

		local snippet
		snippet=$(mktemp)
		# 'can_umount' is a separate helper upstream; guard it in case a partial
		# backport already added it.
		if ! grep -q 'static int can_umount' "$ns"; then
			cat >>"$snippet" <<'EOF'
static int can_umount(const struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);

	if (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE | UMOUNT_NOFOLLOW))
		return -EINVAL;
	if (!may_mount())
		return -EPERM;
	if (path->dentry != path->mnt->mnt_root)
		return -EINVAL;
	if (!check_mnt(mnt))
		return -EINVAL;
	if (mnt->mnt.mnt_flags & MNT_LOCKED) /* Check optimistically */
		return -EINVAL;
	if (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN))
		return -EPERM;
	return 0;
}

EOF
		fi
		cat >>"$snippet" <<'EOF'
int path_umount(struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);
	int ret;

	ret = can_umount(path, flags);
	if (!ret)
		ret = do_umount(mnt, flags);

	/* we mustn't call path_put() as that would clear mnt_expiry_mark */
	dput(path->dentry);
	mntput_no_expire(mnt);
	return ret;
}

EOF

		# Insert before the opening '/*' of the anchor comment block.
		local lineno start
		lineno=$(grep -n "$anchor" "$ns" | head -n1 | cut -d: -f1)
		start=$lineno
		while [ "$start" -gt 1 ] && ! sed -n "${start}p" "$ns" | grep -q '/\*'; do
			start=$((start - 1))
		done

		local tmp
		tmp=$(mktemp)
		head -n "$((start - 1))" "$ns" >"$tmp"
		cat "$snippet" >>"$tmp"
		tail -n "+${start}" "$ns" >>"$tmp"
		mv "$tmp" "$ns"
		rm -f "$snippet"

		grep -q '^int path_umount' "$ns" || die "path_umount() insertion failed"

		# The snippet ends with mntput_no_expire(), which is a static helper in
		# 4.19's fs/namespace.c. If a tree names it differently the backport
		# turns into an implicit declaration and clang fails the whole file:
		#   fs/namespace.c: error: implicit declaration of function
		#       'mntput_noexpire' [-Werror,-Wimplicit-function-declaration]
		if grep -q 'mntput_no_expire' "$ns" "$internal_h" 2>/dev/null; then
			debug "mntput_no_expire() is available to the backport"
		else
			warn "no declaration of mntput_no_expire() in this tree; the path_umount snippet may not compile"
		fi

		ok "path_umount() backported into fs/namespace.c (kernel ${kver})"
	fi

	# Declare prototype in fs/internal.h to satisfy -Werror=missing-prototypes.
	if [ -f "$internal_h" ] && ! grep -q 'path_umount' "$internal_h"; then
		python3 - "$internal_h" <<'PY'
import sys

p = sys.argv[1]
txt = open(p, 'r', encoding='utf-8').read()
decl = 'extern int path_umount(struct path *path, int flags);\n'

# fs/internal.h has no include guard on 4.19 -- its only preprocessor block is
# `#ifdef CONFIG_BLOCK/#else/#endif`, so "insert before the last #endif" would
# hide the prototype in the CONFIG_BLOCK=n branch. Only treat a leading
# #ifndef .. trailing #endif pair as a guard; otherwise append at the end,
# which sits at top level and is legal to repeat when the header is included
# more than once.
guarded = txt.lstrip().startswith('#ifndef') and txt.rstrip().endswith('#endif')
if guarded:
    idx = txt.rstrip().rfind('#endif')
    txt = txt[:idx] + decl + '\n' + txt[idx:]
else:
    if not txt.endswith('\n'):
        txt += '\n'
    txt += '\n' + decl

open(p, 'w', encoding='utf-8').write(txt)
PY
		ok "declared path_umount() prototype in fs/internal.h"
	fi

	summary "| path_umount | backported (kernel ${kver}) |"
	endgroup
}

# ============================================================== extra patches

SUKISU_PATCH_REPO=${SUKISU_PATCH_REPO:-https://github.com/SukiSU-Nova/SukiSU_patch.git}

# Clone the shared patch/tool repo once, on demand.
sukisu_patch_dir() {
	local dir="${WORKSPACE}/SukiSU_patch"
	if [ ! -d "$dir" ]; then
		git_clone_ref "$SUKISU_PATCH_REPO" "" "$dir"
	fi
	printf '%s' "$dir"
}

# hide_stuff removes the most obvious KernelSU fingerprints from the build.
hide_stuff_apply() {
	group "Applying hide_stuff"
	local dir patch
	dir=$(sukisu_patch_dir)
	patch="${dir}/69_hide_stuff.patch"
	[ -f "$patch" ] || { warn "69_hide_stuff.patch not found in the patch repo; skipping"; endgroup; return 0; }
	( cd "$KERNEL_DIR" && apply_patch "$patch" 1 ) || warn "hide_stuff did not apply cleanly; continuing"
	endgroup
}

# Some vendor 4.19 arm64 trees carry backports that use the aarch64_insn_*()
# encoder helpers without adding `#include <asm/insn.h>`. Under GCC that is only
# a warning, but clang promotes implicit function declarations to an error and
# the enum constants (AARCH64_INSN_REGTYPE_RD, AARCH64_INSN_MOVEWIDE_KEEP, ...)
# hard-fail as undeclared identifiers.
#
# On LOS-Munch this breaks arch/arm64/kernel/module-plts.c as soon as
# CONFIG_ARM64_ERRATUM_843419=y pulls module_emit_veneer_for_adrp() into the
# build:
#
#   module-plts.c:59:7: error: implicit declaration of function
#       'aarch64_insn_decode_register' [-Werror,-Wimplicit-function-declaration]
#   module-plts.c:59:36: error: use of undeclared identifier 'AARCH64_INSN_REGTYPE_RD'
#   make[2]: *** [scripts/Makefile.build:338: arch/arm64/kernel/module-plts.o] Error 1
#
# The declarations do exist in arch/arm64/include/asm/insn.h, so the fix is to
# add the missing include rather than to disable -Werror or drop the erratum.
# Scan every arm64 C file so sibling offenders (kvm, bpf jit, patching) are
# covered by the same pass instead of failing one CI run at a time.
arm64_insn_include_fix() {
	group "Ensuring <asm/insn.h> is included wherever aarch64_insn_* is used"

	local root="${KERNEL_DIR}/arch/arm64"
	if [ ! -d "$root" ]; then
		warn "arch/arm64 not found; skipping the insn.h include fix"
		endgroup; return 0
	fi

	local f ln fixed=0
	local -a offenders=()

	while IFS= read -r f; do
		[ -n "$f" ] || continue
		# Already declared properly.
		grep -q '#include <asm/insn\.h>' "$f" && continue
		# Only touch files that actually reference the encoder API.
		grep -qE '\baarch64_insn_[a-z_]+\s*\(|AARCH64_INSN_[A-Z0-9_]+' "$f" || continue
		offenders+=("$f")
	done < <(find "$root" -type f -name '*.c' -not -path '*/include/*' 2>/dev/null | sort)

	if [ ${#offenders[@]} -eq 0 ]; then
		info "every arm64 source that uses aarch64_insn_* already includes asm/insn.h"
		endgroup; return 0
	fi

	for f in "${offenders[@]}"; do
		# Insert after the last include of the prologue block, which keeps the
		# linux/*-then-asm/* grouping the kernel style expects.
		ln=$(head -n 80 "$f" | grep -n '^#include' | tail -n 1 | cut -d: -f1)
		if [ -z "$ln" ]; then
			warn "no include block found in ${f#"$KERNEL_DIR"/}; cannot add asm/insn.h"
			continue
		fi

		awk -v ln="$ln" '
			NR == ln { print; print ""; print "#include <asm/insn.h>"; next }
			{ print }
		' "$f" > "${f}.insnfix" && mv "${f}.insnfix" "$f" || {
			rm -f "${f}.insnfix"
			die "failed to patch ${f#"$KERNEL_DIR"/}"
		}

		grep -q '#include <asm/insn\.h>' "$f" \
			|| die "asm/insn.h include did not land in ${f#"$KERNEL_DIR"/}"
		info "added <asm/insn.h> to ${f#"$KERNEL_DIR"/}"
		fixed=$((fixed + 1))
	done

	# The erratum path is the one that actually bit us; make its absence fatal
	# so a silent include miss can never burn another full CI run.
	local plts="${KERNEL_DIR}/arch/arm64/kernel/module-plts.c"
	if [ -f "$plts" ]; then
		grep -q '#include <asm/insn\.h>' "$plts" \
			|| die "arch/arm64/kernel/module-plts.c still lacks asm/insn.h"
	fi

	ok "patched ${fixed} file(s) missing <asm/insn.h>"
	endgroup
}

# arch/arm64/lib/memcpy.S carries a fossil:
#
#   .weak memcpy
#   ENTRY(__memcpy)
#   ENTRY(memcpy)
#
# ENTRY() expands to `.globl memcpy`, so the weak binding is overridden two lines
# later and the symbol has always ended up global -- gas quietly accepts the
# rebinding, clang's integrated assembler refuses it:
#
#   /tmp/memcpy-b2d705.s:819:1: error: memcpy changed binding to STB_GLOBAL
#
# Dropping the stray `.weak` therefore does not change the object at all; it only
# stops the assembler from complaining about an intent the file never had. Do it
# for every string function in arch/arm64/lib that still has the pattern.
arm64_weak_alias_fix() {
	group "Dropping .weak directives that ENTRY() immediately overrides"

	local lib="${KERNEL_DIR}/arch/arm64/lib"
	if [ ! -d "$lib" ]; then
		warn "arch/arm64/lib not found; skipping the weak-alias fix"
		endgroup; return 0
	fi

	local rc=0
	python3 - "$lib" <<'PY' || rc=$?
import glob
import os
import re
import sys

lib = sys.argv[1]
total = 0

for path in sorted(glob.glob(os.path.join(lib, '*.S'))):
    with open(path, encoding='utf-8', errors='replace') as fh:
        lines = fh.readlines()
    text = ''.join(lines)

    # Only touch a `.weak X` whose symbol this same file also ENTRY()s; anything
    # else (a genuine weak fallback) must stay weak.
    entrys = set(re.findall(r'^\s*ENTRY\s*\(\s*(\w+)\s*\)', text, re.M))
    entrys |= set(re.findall(r'^\s*SYM_FUNC_START\s*\(\s*(\w+)\s*\)', text, re.M))

    out, changed = [], False
    for line in lines:
        m = re.match(r'^(\s*)\.weak\s+(\w+)\s*$', line.rstrip('\n'))
        if m and m.group(2) in entrys:
            out.append(f'{m.group(1)}/* .weak {m.group(2)} dropped: ENTRY() makes '
                       f'it global anyway and clang rejects the rebinding */\n')
            changed = True
            total += 1
            continue
        out.append(line)

    if changed:
        with open(path, 'w', encoding='utf-8') as fh:
            fh.writelines(out)
        print(f'  fixed {path}')

print(f'  {total} .weak directive(s) dropped')
PY

	if [ "$rc" -ne 0 ]; then
		die "arm64 weak-alias fix failed (exit ${rc})"
	fi
	endgroup
}

# Vendor subdirectory Makefiles sometimes force -Werror locally:
#
#   drivers/vservices/Makefile: ccflags-y += -Werror
#
# and then any diagnostic a newer clang adds by default becomes fatal, e.g.
#
#   drivers/vservices/session.c:1907:23: error: variable 'transport' set but not
#       used [-Werror,-Wunused-but-set-variable]
#
# Those flags exist to discipline code the vendor still controls, not to stop a
# third party from rebuilding the tree with a different compiler. Strip -Werror
# from the vendor Makefiles so such warnings stay warnings.
vendor_werror_strip() {
	group "Removing hard -Werror from vendor subdirectory Makefiles"

	local rc=0
	python3 - "${KERNEL_DIR}/drivers" <<'PY' || rc=$?
import glob
import os
import re
import sys

root = sys.argv[1]
if not os.path.isdir(root):
    print('  no drivers directory; nothing to do')
    sys.exit(0)

TOKEN = re.compile(r'\s*-Werror(?:=[A-Za-z0-9_-]+)?')
files = 0
removed = 0

for path in sorted(glob.glob(os.path.join(root, '**', 'Makefile'), recursive=True)):
    with open(path, encoding='utf-8', errors='replace') as fh:
        lines = fh.readlines()

    out, changed = [], False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith('#') or '-Werror' not in line:
            out.append(line)
            continue
        new, n = TOKEN.subn('', line.rstrip('\n'))
        if not n:
            out.append(line)
            continue
        removed += n
        changed = True
        # `ccflags-y +=` with everything stripped would be a syntax error.
        if re.match(r'^\s*[A-Za-z0-9_.-]+\s*\+?=\s*$', new):
            out.append(f'# {line.rstrip()}\n')
        else:
            out.append(new + '\n')
        print(f'  {path}: {stripped} -> {new.strip()}')

    if changed:
        with open(path, 'w', encoding='utf-8') as fh:
            fh.writelines(out)
        files += 1

print(f'  removed {removed} -Werror flag(s) from {files} Makefile(s)')
PY

	if [ "$rc" -ne 0 ]; then
		die "vendor -Werror strip failed (exit ${rc})"
	fi
	endgroup
}

# arm64 has no 128-bit vector immediate, so a constant wider than 64 bits has to
# be materialised through a literal pool -- which is what
#
#   ldr q8, =0x30000000200000001
#
# asks the assembler to synthesise. GCC's gas accepts it, and so does the clang
# that built this phone (CONFIG_CLANG_VERSION=100007), but clang 14's integrated
# assembler rejects the 96-bit value outright:
#
#   arch/arm64/crypto/aes-modes.S:235:11: error: literal value out of range
#       for directive
#     ldr q8, =0x30000000200000001
#
# arch/arm64/crypto/Makefile always builds aes-ce.o (AES_CE), so this is a hard
# stop, not an optional feature. Rewrite such loads into the equivalent
# GPR + INS sequence that every assembler accepts, preserving the exact lanes.
arm64_big_literal_fix() {
	group "Rewriting arm64 vector literals wider than 64 bits"

	local root="${KERNEL_DIR}/arch/arm64"
	if [ ! -d "$root" ]; then
		warn "arch/arm64 not found; skipping the big-literal fix"
		endgroup; return 0
	fi

	local rc=0
	python3 - "$root" <<'PY' || rc=$?
import glob
import os
import re
import sys

root = sys.argv[1]
PAT = re.compile(r'^([ \t]*)ldr\s+q(\d+)\s*,\s*=0x([0-9a-fA-F]+)\s*(?:/\*(.*?)\*/)?\s*$')
total = 0
changed = 0

for path in sorted(glob.glob(os.path.join(root, '**', '*.S'), recursive=True)):
    with open(path, encoding='utf-8', errors='replace') as fh:
        lines = fh.readlines()

    out, touched = [], False
    for lineno, line in enumerate(lines, 1):
        m = PAT.match(line.rstrip('\n'))
        if not m:
            out.append(line)
            continue
        indent, reg, hexval = m.group(1), m.group(2), m.group(3)
        value = int(hexval, 16)
        if value < (1 << 64):
            out.append(line)          # fits in a .quad; nothing to do
            continue
        if value >= (1 << 128):
            print(f'  error: {path}:{lineno}: literal exceeds 128 bits')
            sys.exit(4)
        low = value & ((1 << 64) - 1)
        high = value >> 64
        words = [(low >> (32 * i)) & 0xFFFFFFFF for i in range(2)] + \
                [(high >> (32 * i)) & 0xFFFFFFFF for i in range(2)]

        # Scratch GPR: ip0 unless the surrounding code already uses it.
        window = ''.join(lines[max(0, lineno - 12):lineno + 12])
        if re.search(r'\bx16\b', window) and not re.search(r'\bx17\b', window):
            scratch = 'x17'
        elif re.search(r'\bx16\b', window) and re.search(r'\bx17\b', window):
            print(f'  error: {path}:{lineno}: x16 and x17 both live; '
                  'refusing to guess a scratch register')
            sys.exit(5)
        else:
            scratch = 'x16'

        out.append(f'{indent}/* 0x{hexval} does not fit a vector immediate; '
                   'materialised for clang 14 */\n')
        for half in (0, 1):
            lo, hi = words[2 * half], words[2 * half + 1]
            out.append(f'{indent}mov\t{scratch}, #{lo}\n')
            if hi:
                out.append(f'{indent}movk\t{scratch}, #{hi}, lsl #32\n')
            out.append(f'{indent}ins\tv{reg}.d[{half}], {scratch}\n')
        touched = True
        total += 1
        print(f'  rewrote {path}:{lineno}: v{reg} 0x{hexval} '
              f'-> lanes {words[0]},{words[1]},{words[2]},{words[3]} via {scratch}')

    if touched:
        with open(path, 'w', encoding='utf-8') as fh:
            fh.writelines(out)
        changed += 1

print(f'  {total} literal(s) rewritten in {changed} file(s)')
PY

	if [ "$rc" -ne 0 ]; then
		die "arm64 big-literal rewrite failed (exit ${rc})"
	fi
	endgroup
}

# Some vendor 4.19 trees are hybrids: drivers/cpuidle/governors/menu.c carries
# Android's three-argument select() callback (drv, dev, bool *stop_tick) while
# include/linux/cpuidle.h and drivers/cpuidle/cpuidle.c still use the upstream
# two-argument ABI. Nothing catches it until CONFIG_CPU_IDLE_GOV_MENU is
# actually built, and then clang stops on
#
#   drivers/cpuidle/governors/menu.c:598:12: error: incompatible function
#     pointer types initializing 'int (*)(struct cpuidle_driver *,
#     struct cpuidle_device *)' with an expression of type
#     'int (struct cpuidle_driver *, struct cpuidle_device *, bool *)'
#
# The third parameter is vestigial here: every use in this tree is a write of
# `*stop_tick = false;` that no caller ever reads, so dropping the parameter and
# those stores is behaviour-preserving and makes the file buildable again. The
# fix is skipped when the tree really does use the three-argument ABI, so a
# correct tree is never rewritten.
cpuidle_menu_signature_fix() {
	local govdir="${KERNEL_DIR}/drivers/cpuidle/governors"
	local hdr="${KERNEL_DIR}/include/linux/cpuidle.h"
	group "Aligning cpuidle governors with the tree's governor ABI"

	if [ ! -d "$govdir" ]; then
		info "no drivers/cpuidle/governors directory; nothing to do"
		endgroup; return 0
	fi
	[ -f "$hdr" ] || die "include/linux/cpuidle.h not found"

	local rc=0
	python3 - "$govdir" "$hdr" <<'PY' || rc=$?
import glob
import re
import sys

govdir, hdr = sys.argv[1], sys.argv[2]

with open(hdr, encoding='utf-8', errors='replace') as fh:
    header = fh.read()

m = re.search(r'\(\*select\)\s*\(([^)]*)\)', header)
if m is None:
    print('  warn: could not locate the select() field in cpuidle.h; '
          'assuming the upstream two-argument ABI')
    abi_args = 2
else:
    abi_args = m.group(1).count(',') + 1

if abi_args >= 3:
    # A consistent Android tree has the third parameter everywhere: the header
    # declares it and cpuidle.c passes it. There is nothing to rewrite, and the
    # caller must not run the "still three-argument" assertion in this case.
    print('  info: this tree uses the three-argument governor ABI throughout; '
          'leaving the governors alone')
    sys.exit(7)

fixed = 0
for path in sorted(glob.glob(govdir + '/*.c')):
    with open(path, encoding='utf-8', errors='replace') as fh:
        text = fh.read()
    if 'stop_tick' not in text:
        continue

    before = text
    # Drop the parameter from the definition, including a line-broken form.
    text = re.sub(
        r'(\b[a-z_]+_select\s*\(\s*struct cpuidle_driver \*drv,\s*'
        r'struct cpuidle_device \*dev)\s*,\s*bool\s*\*\s*stop_tick\s*\)',
        r'\1)', text)

    # Drop the doc-comment line, if there is one.
    text = re.sub(r'[ \t]*\*[ \t]*@stop_tick:.*\n', '', text)

    # Drop the writes; nothing reads the pointer on this ABI.
    text = re.sub(r'[ \t]*\*[ \t]*stop_tick[ \t]*=[^;\n]*;\n', '', text)

    if text != before:
        with open(path, 'w', encoding='utf-8') as fh:
            fh.write(text)
        fixed += 1
        print(f'  fixed {path}')

    left = re.findall(r'\bstop_tick\b', text)
    if left:
        print(f'  error: {path} still mentions stop_tick after the rewrite')
        sys.exit(3)

print(f'  {fixed} governor file(s) rewritten for the two-argument ABI')
PY

	if [ "$rc" -eq 7 ]; then
		# Consistent Android ABI: the third parameter is real, not vestigial,
		# so the mismatch this step exists for cannot occur here.
		summary "| cpuidle governor ABI | three-argument, consistent |"
		endgroup
		return 0
	fi
	if [ "$rc" -ne 0 ]; then
		die "cpuidle governor signature fix failed (exit ${rc})"
	fi

	# The governor pointer initialiser is the thing that broke; make sure the
	# file we know about no longer carries a mismatched signature. This only
	# runs after a rewrite, because a tree that legitimately keeps the
	# three-argument ABI returns above.
	local menu="${govdir}/menu.c"
	if [ -f "$menu" ] && grep -q 'bool \*stop_tick' "$menu"; then
		die "drivers/cpuidle/governors/menu.c still declares a three-argument select()"
	fi

	summary "| cpuidle governor ABI | aligned |"
	endgroup
}

# Qualcomm's clock-scaling code in drivers/mmc/core/core.c asks whether the
# card is busy running background operations before it changes the bus clock:
#
#   drivers/mmc/core/core.c:337: error: implicit declaration of function
#       'mmc_card_doing_bkops' [-Werror,-Wimplicit-function-declaration]
#
# The helper is a one-line predicate that upstream and the MIUI tree keep in
# drivers/mmc/core/card.h next to mmc_card_configured_manual_bkops() and
# friends, but this tree carries neither the declaration nor a definition
# anywhere, so the reference is simply dangling. Re-add it where the sibling
# helpers live, with the standard semantics: EXT_CSD[BKOPS_STATUS] is 0 while
# the device is idle and 1..3 while it is doing background operations, and
# card->ext_csd.raw_bkops_status mirrors exactly that byte.
mmc_bkops_helper_fix() {
	group "Restoring mmc_card_doing_bkops() for the Qualcomm clock-scaling path"

	local core="${KERNEL_DIR}/drivers/mmc/core/core.c"
	local cardh="${KERNEL_DIR}/drivers/mmc/core/card.h"

	if [ ! -f "$core" ]; then
		info "this tree has no drivers/mmc/core/core.c; nothing to do"
		endgroup; return 0
	fi
	if ! grep -q 'mmc_card_doing_bkops' "$core"; then
		info "core.c does not reference mmc_card_doing_bkops(); nothing to do"
		endgroup; return 0
	fi

	# A declaration, a static inline or even a preprocessor macro anywhere in
	# the MMC headers means the tree is already consistent, and adding a second
	# definition would be a redefinition/redefinition-by-macro error. Xiaomi's
	# 4.19 tree, for instance, defines it as
	#   #define mmc_card_doing_bkops(c) ((c)->state & MMC_STATE_DOING_BKOPS)
	# so the check must not be limited to a function prototype, and core.c
	# itself must be excluded (it is where the only reference lives).
	if grep -rqs --include='*.h' 'mmc_card_doing_bkops' \
		"${KERNEL_DIR}/drivers/mmc" "${KERNEL_DIR}/include/linux/mmc"; then
		info "mmc_card_doing_bkops() is already provided by this tree's headers"
		endgroup; return 0
	fi

	[ -f "$cardh" ] || die "drivers/mmc/core/card.h not found; cannot place mmc_card_doing_bkops()"

	python3 - "$cardh" <<'PY'
import sys

path = sys.argv[1]
with open(path, encoding='utf-8') as fh:
    text = fh.read()

if 'mmc_card_doing_bkops' in text:
    sys.exit(0)

helper = '''
/*
 * Whether the card is currently busy with background operations. The BKOPS
 * status byte (EXT_CSD[246]) reads 0 while the device is idle and 1..3 while
 * it is performing background operations, so anything non-zero means the card
 * must not have its bus clock changed underneath it.
 */
static inline bool mmc_card_doing_bkops(struct mmc_card *card)
{
	return card->ext_csd.raw_bkops_status != 0;
}
'''

idx = text.rfind('#endif')
if idx == -1:
    raise SystemExit('card.h has no trailing #endif')
text = text[:idx] + helper + '\n' + text[idx:]
with open(path, 'w', encoding='utf-8') as fh:
    fh.write(text)
PY

	grep -q 'mmc_card_doing_bkops' "$cardh" \
		|| die "failed to add mmc_card_doing_bkops() to drivers/mmc/core/card.h"

	ok "declared mmc_card_doing_bkops() in drivers/mmc/core/card.h"
	endgroup
}

# Some Qualcomm exports cannot be typed by genksyms (the usual culprit is a
# __packed union passed by value). modpost then reports
#
#   WARNING: EXPORT symbol "gsi_write_channel_scratch" [vmlinux] version
#   generation failed, symbol will not be versioned.
#
# and never emits __crc_<sym>, so include/linux/export.h's kcrctab slot keeps a
# .weak reference with nothing behind it. GNU ld resolves an undefined weak to 0
# and stores that silently -- which is what the stock image did. ld.lld treats it
# as preemptible instead and refuses to place an ABS32 against it while vmlinux
# is linked -shared:
#
#   ld.lld: error: relocation R_AARCH64_ABS32 cannot be used against symbol
#   '__crc_gsi_write_channel_scratch'; recompile with -fPIC
#
# Defining the symbol in C does not help (it lands in .bss, still section-based),
# and .globl in the same file is rejected outright:
#
#   error: __crc_gsi_write_channel_scratch changed binding to STB_GLOBAL
#
# What does work, verified end to end with ld.lld against this exact asm
# sequence: mark it *hidden*. Visibility, unlike binding, may be changed after
# the fact, and a hidden symbol is not preemptible, so lld folds the absolute
# value into the section and no relocation survives. The stored CRC is then 0,
# byte-identical to what GNU ld produced for the shipping kernel.
modversions_weak_crc_fix() {
	group "Pinning genksyms' rejects to an absolute CRC so ld.lld can link vmlinux"

	local spec file sym
	# <path relative to the kernel tree>:<symbol>, space separated.
	# Explicit "-" (not ":-") so an intentional empty/none really disables it.
	local specs=${MODVERSIONS_CRC_WEAK_SYMS-drivers/platform/msm/gsi/gsi.c:gsi_write_channel_scratch}

	case "$specs" in
		"" | none | None | NONE)
			info "MODVERSIONS_CRC_WEAK_SYMS=${specs:-empty}; nothing pinned, leaving modpost alone"
			endgroup
			return 0
			;;
	esac

	for spec in $specs; do
		file="${KERNEL_DIR}/${spec%%:*}"
		sym="${spec##*:}"

		if [ ! -f "$file" ]; then
			info "${spec%%:*}: not in this tree; skipping"
			continue
		fi
		# Only act when this file is where the export actually lives, so a
		# stale entry in the list can never inject a stray symbol.
		if ! grep -qE "^[[:space:]]*EXPORT_SYMBOL(_GPL)?\(${sym}\)" "$file"; then
			info "${sym}: not exported from ${spec%%:*}; skipping"
			continue
		fi
		if grep -q "__crc_${sym}\b" "$file"; then
			info "${sym}: CRC pin already present"
			continue
		fi

		python3 - "$file" "$sym" <<'PY'
import sys

path, sym = sys.argv[1], sys.argv[2]
with open(path, encoding='utf-8') as fh:
    text = fh.read()

if f'__crc_{sym}' in text:
    sys.exit(0)

block = f'''
/*
 * genksyms cannot type this export (a packed union passed by value), so
 * modpost emits no CRC and this object's ___kcrctab_{sym} slot keeps the
 * .weak reference that include/linux/export.h emitted, with no definition
 * behind it. GNU ld folded that to 0, which is what the shipping kernel
 * stores; ld.lld instead sees a preemptible symbol and rejects the ABS32
 * relocation when vmlinux is linked -shared.
 *
 * Changing the binding here is refused by the integrated assembler, but
 * visibility may be tightened: hidden makes the symbol non-preemptible, so the
 * absolute value is folded in at assembly time and no relocation survives.
 * Result: the kcrctab holds 0, matching the stock image byte for byte.
 */
__asm__(".hidden __crc_{sym}\\n"
        ".set    __crc_{sym}, 0\\n");
'''

if not text.endswith('\n'):
    text += '\n'
with open(path, 'w', encoding='utf-8') as fh:
    fh.write(text + block)
PY

		grep -q "__crc_${sym}\b" "$file" \
			|| die "failed to pin __crc_${sym} in ${spec%%:*}"
		ok "__crc_${sym} pinned absolute in ${spec%%:*}"
	done

	endgroup
}

# Manual/syscall hook patches for pre-GKI trees, used when the fork expects the
# hooks to already exist in the kernel source rather than hooking via kprobes.
hooks_patch_apply() {
	local variant=${KSU_VARIANT:-none} kver
	kver=$(kernel_version "$KERNEL_DIR") || return 0

	group "Applying manual syscall hooks (kernel ${kver})"

	local patched=false

	# Highest priority: the hook patch vendored in this repo, which is written
	# for the generic upstream 4.19 syscall layout and has been verified to
	# apply to vendor trees such as LOS-Munch with only small line offsets.
	# Doing this first removes the dependency on cloning ReSukiSU_Patches at
	# build time -- a failed clone used to fall through silently to
	# patches/legacy_ksu_hooks.sh, which emits the *pre-static_key* hooks
	# (ksu_vfs_read_hook / ksu_input_hook / ksu_execveat_hook). BakaSU's
	# manual_hook_check.mk flags those as "incompatible hook" and errors out,
	# so the fallback could never produce a buildable kernel.
	local bundled="${REPO_ROOT}/patches/ksu_manual_hook_${kver}.patch"
	if [ -f "$bundled" ]; then
		if ( cd "$KERNEL_DIR" && apply_patch "$bundled" 1 ); then
			patched=true
			info "used the vendored manual-hook patch for kernel ${kver}"
		else
			warn "the vendored hook patch did not apply to this tree; trying upstream"
		fi
	fi

	# ReSukiSU publishes scope-minimised hook patches keyed by kernel version.
	if ! $patched && [ "$variant" = "resukisu" ]; then
		local dir="${WORKSPACE}/ReSukiSU_Patches"
		[ -d "$dir" ] || retry 3 git clone -q --depth=1 \
			https://github.com/ReSukiSU/ReSukiSU_Patches.git "$dir" || true
		local p="${dir}/scope-minimized/kernel-${kver}.patch"
		if [ -f "$p" ]; then
			if ( cd "$KERNEL_DIR" && apply_patch "$p" 1 ); then
				patched=true
			fi
		else
			info "ReSukiSU ships no scope-minimized patch for kernel ${kver}"
		fi
	fi

	# SukiSU's patch repo carries per-version hook patches too.
	if ! $patched && { [ "$variant" = "sukisu-nova" ] || [ "$variant" = "sukisu-ultra" ]; }; then
		local dir p
		dir=$(sukisu_patch_dir)
		for p in "${dir}/${kver}/"*hook*.patch "${dir}/hooks/syscall_hooks.patch"; do
			[ -f "$p" ] || continue
			if ( cd "$KERNEL_DIR" && apply_patch "$p" 1 ); then
				patched=true
				break
			fi
		done
	fi

	if ! $patched; then
		# The legacy sed script emits the legacy hooks (ksu_vfs_read_hook,
		# ksu_input_hook, ksu_execveat_hook). BakaSU/ReSukiSU's
		# tools/manual_hook_check.mk rejects those outright with
		# "<name> is incompatible hook", so running it can only produce a tree
		# that fails later inside the kernel build. Fail here instead, while
		# the cause is still obvious.
		die "no manual-hook patch could be applied to this tree.
   Tried: ${REPO_ROOT}/patches/ksu_manual_hook_${kver}.patch, then the upstream
   per-version patches. The kernel sources do not match any of them.
   Do not fall back to patches/legacy_ksu_hooks.sh: it only emits the legacy
   hook names that BakaSU rejects as incompatible. Instead add a hook patch for
   this tree, or switch KSU_HOOK_MODE to kprobes/tracepoint for this kernel."
	fi

	# Verify the exact hooks BakaSU checks for, so any missing one is reported
	# here rather than 15 minutes later inside the kernel build.
	local -a missing=()
	local need
	for need in \
		"fs/exec.c:ksu_handle_execveat" \
		"fs/open.c:ksu_handle_faccessat" \
		"fs/stat.c:ksu_handle_stat" \
		"fs/stat.c:ksu_handle_newfstat_ret" \
		"fs/stat.c:ksu_handle_fstat64_ret" \
		"kernel/reboot.c:ksu_handle_sys_reboot"; do
		local _f=${need%%:*} _s=${need##*:}
		[ -f "${KERNEL_DIR}/${_f}" ] || { missing+=("${_f} (file absent)"); continue; }
		grep -qF "$_s" "${KERNEL_DIR}/${_f}" || missing+=("${_f}:${_s}")
	done

	# Anything from the pre-static_key era is fatal for BakaSU.
	local bad
	for bad in \
		"fs/read_write.c:ksu_vfs_read_hook" \
		"drivers/input/input.c:ksu_input_hook" \
		"fs/exec.c:ksu_execveat_hook" \
		"fs/read_write.c:ksu_init_rc_hook" \
		"fs/stat.c:ksu_init_rc_hook"; do
		local _bf=${bad%%:*} _bs=${bad##*:}
		if [ -f "${KERNEL_DIR}/${_bf}" ] && grep -qF "$_bs" "${KERNEL_DIR}/${_bf}"; then
			die "legacy hook ${_bs} is still present in ${_bf}.
   BakaSU's manual_hook_check.mk rejects it as an incompatible hook. Remove
   that block before building."
		fi
	done

	if [ "${#missing[@]}" -ne 0 ]; then
		warn "manual-hook patch applied but these required hooks are missing:"
		local m
		for m in "${missing[@]}"; do
			warn "  ${m}"
		done
		die "BakaSU would reject this kernel in tools/manual_hook_check.mk.
   Add the missing calls, then re-run."
	fi

	ok "manual syscall hooks verified: execveat, faccessat, stat/newfstat/fstat64, sys_reboot"
	endgroup
}

# ============================================================= Baseband-guard

bbg_apply() {
	local repo=${BBG_REPO:-https://github.com/vc-teahouse/Baseband-guard.git}
	local ref=${BBG_REF:-main}

	group "Installing Baseband-guard"
	ref_exists "$repo" "$ref" || die "Baseband-guard ref '${ref}' does not exist in ${repo}"

	local bbg_dir="${WORKSPACE}/Baseband-guard"
	git_clone_ref "$repo" "$ref" "$bbg_dir"

	if [ -f "${bbg_dir}/setup.sh" ]; then
		( cd "$KERNEL_DIR" && bash "${bbg_dir}/setup.sh" ) \
			|| die "Baseband-guard setup.sh failed"
	else
		die "unexpected Baseband-guard layout: setup.sh missing in ${bbg_dir}"
	fi

	local sec_kconfig="${KERNEL_DIR}/security/Kconfig"
	if [ -f "$sec_kconfig" ] && ! grep -q 'baseband_guard' "$sec_kconfig"; then
		sed_i -E '/^[[:space:]]*config[[:space:]]+LSM$/,/^help$/{
			/^[[:space:]]*default[[:space:]]+/ {
				/baseband_guard/! s/selinux/selinux,baseband_guard/
			}
		}' "$sec_kconfig"
		if grep -q 'baseband_guard' "$sec_kconfig"; then
			ok "registered baseband_guard in security/Kconfig CONFIG_LSM defaults"
		else
			warn "could not auto-register baseband_guard in security/Kconfig; set CONFIG_LSM manually if needed"
		fi
	fi

	export_env BBG_STATUS "applied"
	ok "Baseband-guard installed (${ref})"
	summary "| Baseband-guard | applied (\`${ref}\`) |"
	endgroup
}

bbg_defconfig() {
	local defconfig=$1
	kconf_enable "$defconfig" CONFIG_BBG
}

# ================================================= Containers (LXC / Docker)

# Patch cgroup_add_file() so cgroup v1 mounted with noprefix still exposes
# subsystem-prefixed symlinks (e.g. cpu.shares, memory.limit_in_bytes) that
# Docker / runc / LXC expect on Android kernels.
container_cgroup_patch_apply() {
	group "Applying container cgroup symlink patch"
	local cgroup_c=""
	if [ -f "${KERNEL_DIR}/kernel/cgroup/cgroup.c" ]; then
		cgroup_c="${KERNEL_DIR}/kernel/cgroup/cgroup.c"
	elif [ -f "${KERNEL_DIR}/kernel/cgroup.c" ]; then
		cgroup_c="${KERNEL_DIR}/kernel/cgroup.c"
	else
		warn "cgroup.c not found in kernel tree; skipping container cgroup symlink patch"
		endgroup
		return 0
	fi

	if grep -q 'CGRP_ROOT_NOPREFIX' "$cgroup_c" && grep -q 'kernfs_create_link' "$cgroup_c"; then
		info "container cgroup symlink patch is already present in ${cgroup_c#${KERNEL_DIR}/}"
		export_env CONTAINER_CGROUP_PATCHED "true"
		endgroup
		return 0
	fi

	python3 - "$cgroup_c" <<'PY'
import re, sys

path = sys.argv[1]
txt = open(path, 'r', encoding='utf-8').read()

m = re.search(r'^[ \t]*(?:static\s+)?int\s+cgroup_add_file\s*\([^)]*\)\s*\{', txt, re.M)
if not m:
    sys.stderr.write(f"error: cgroup_add_file() not found in {path}\n")
    sys.exit(1)

brace_start = m.end() - 1
depth = 0
i = brace_start
in_str = None
in_line_comment = False
in_block_comment = False
n = len(txt)

while i < n:
    ch = txt[i]
    nxt = txt[i + 1] if i + 1 < n else ''
    if in_line_comment:
        if ch == '\n':
            in_line_comment = False
    elif in_block_comment:
        if ch == '*' and nxt == '/':
            in_block_comment = False
            i += 1
    elif in_str:
        if ch == '\\':
            i += 1
        elif ch == in_str:
            in_str = None
    else:
        if ch == '/' and nxt == '/':
            in_line_comment = True
            i += 1
        elif ch == '/' and nxt == '*':
            in_block_comment = True
            i += 1
        elif ch in ('"', "'"):
            in_str = ch
        elif ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                break
    i += 1

if depth != 0:
    sys.stderr.write(f"error: unbalanced braces in cgroup_add_file() in {path}\n")
    sys.exit(1)

body = txt[brace_start:i + 1]
if not re.search(r'\bkn\b', body):
    sys.stderr.write(f"error: expected kernfs_node variable 'kn' in cgroup_add_file() in {path}\n")
    sys.exit(1)

ret_matches = list(re.finditer(r'^[ \t]*return\s+0\s*;', body, re.M))
if not ret_matches:
    sys.stderr.write(f"error: 'return 0;' not found in cgroup_add_file() in {path}\n")
    sys.exit(1)

last_ret = ret_matches[-1]
snippet = (
    "\n#ifdef CONFIG_CPUSETS\n"
    "\tif (cft->ss && (cgrp->root->flags & CGRP_ROOT_NOPREFIX) && !(cft->flags & CFTYPE_NO_PREFIX)) {\n"
    "\t\tchar link_name[CGROUP_FILE_NAME_MAX];\n"
    "\t\tsnprintf(link_name, CGROUP_FILE_NAME_MAX, \"%s.%s\", cft->ss->name, cft->name);\n"
    "\t\tkernfs_create_link(cgrp->kn, link_name, kn);\n"
    "\t}\n"
    "#endif\n"
)

new_body = body[:last_ret.start()] + snippet + body[last_ret.start():]
txt = txt[:brace_start] + new_body + txt[i + 1:]
open(path, 'w', encoding='utf-8').write(txt)
PY

	export_env CONTAINER_CGROUP_PATCHED "true"
	ok "applied container cgroup symlink patch to ${cgroup_c#${KERNEL_DIR}/}"
	summary "| Container cgroup patch | applied (\`${cgroup_c#${KERNEL_DIR}/}\`) |"
	endgroup
}

# Shared base options for both LXC and Docker on Android kernels.
# Deliberately leaves CONFIG_RT_GROUP_SCHED untouched to preserve Android schedtune.
_container_common_defconfig() {
	local defconfig=$1
	kconf_set_many "$defconfig" \
		CONFIG_ANDROID_PARANOID_NETWORK=n \
		CONFIG_NAMESPACES=y \
		CONFIG_NET_NS=y \
		CONFIG_PID_NS=y \
		CONFIG_IPC_NS=y \
		CONFIG_UTS_NS=y \
		CONFIG_USER_NS=y \
		CONFIG_SYSVIPC=y \
		CONFIG_POSIX_MQUEUE=y \
		CONFIG_FHANDLE=y \
		CONFIG_SECCOMP=y \
		CONFIG_SECCOMP_FILTER=y \
		CONFIG_KEYS=y \
		CONFIG_DEVPTS_MULTIPLE_INSTANCES=y \
		CONFIG_CGROUPS=y \
		CONFIG_CGROUP_CPUACCT=y \
		CONFIG_CGROUP_DEVICE=y \
		CONFIG_CGROUP_FREEZER=y \
		CONFIG_CGROUP_SCHED=y \
		CONFIG_CGROUP_PIDS=y \
		CONFIG_CPUSETS=y \
		CONFIG_PROC_PID_CPUSET=y \
		CONFIG_MEMCG=y \
		CONFIG_MEMCG_SWAP=y \
		CONFIG_MEMCG_SWAP_ENABLED=y \
		CONFIG_BLK_CGROUP=y \
		CONFIG_CFS_BANDWIDTH=y \
		CONFIG_FAIR_GROUP_SCHED=y \
		CONFIG_TMPFS=y \
		CONFIG_TMPFS_POSIX_ACL=y \
		CONFIG_TMPFS_XATTR=y \
		CONFIG_EXT4_FS=y \
		CONFIG_EXT4_FS_POSIX_ACL=y \
		CONFIG_EXT4_FS_SECURITY=y \
		CONFIG_BLK_DEV_LOOP=y \
		CONFIG_NETFILTER=y \
		CONFIG_NETFILTER_ADVANCED=y \
		CONFIG_BRIDGE=y \
		CONFIG_VETH=y \
		CONFIG_MACVLAN=y \
		CONFIG_VLAN_8021Q=y \
		CONFIG_IP_NF_IPTABLES=y \
		CONFIG_IP_NF_FILTER=y \
		CONFIG_IP_NF_NAT=y \
		CONFIG_IP_NF_TARGET_MASQUERADE=y \
		CONFIG_NF_NAT=y \
		CONFIG_NF_NAT_IPV4=y \
		CONFIG_NF_NAT_NEEDED=y \
		CONFIG_NF_CONNTRACK=y \
		CONFIG_NF_CONNTRACK_IPV4=y \
		CONFIG_NF_CONNTRACK_IPV6=y
}

lxc_defconfig() {
	local defconfig=$1
	_container_common_defconfig "$defconfig"
	kconf_set_many "$defconfig" \
		CONFIG_UNIX98_PTYS=y \
		CONFIG_CHECKPOINT_RESTORE=y \
		CONFIG_MISC_FILESYSTEMS=y \
		CONFIG_FUSE_FS=y \
		CONFIG_NET_CLS_CGROUP=y \
		CONFIG_CGROUP_NET_PRIO=y \
		CONFIG_CGROUP_NET_CLASSID=y
	ok "applied LXC defconfig options"
}

docker_defconfig() {
	local defconfig=$1
	_container_common_defconfig "$defconfig"
	kconf_set_many "$defconfig" \
		CONFIG_OVERLAY_FS=y \
		CONFIG_OVERLAY_FS_REDIRECT_DIR=y \
		CONFIG_OVERLAY_FS_INDEX=y \
		CONFIG_BLK_DEV_DM=y \
		CONFIG_DM_THIN_PROVISIONING=y \
		CONFIG_BRIDGE_NETFILTER=y \
		CONFIG_IPVLAN=y \
		CONFIG_DUMMY=y \
		CONFIG_VXLAN=y \
		CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y \
		CONFIG_NETFILTER_XT_MATCH_CONNTRACK=y \
		CONFIG_NETFILTER_XT_MATCH_IPVS=y \
		CONFIG_NETFILTER_XT_MATCH_COMMENT=y \
		CONFIG_NETFILTER_XT_MATCH_MARK=y \
		CONFIG_NETFILTER_XT_MATCH_MULTIPORT=y \
		CONFIG_NETFILTER_XT_TARGET_MASQUERADE=y \
		CONFIG_IP_NF_MANGLE=y \
		CONFIG_IP_NF_RAW=y \
		CONFIG_IP6_NF_IPTABLES=y \
		CONFIG_IP6_NF_FILTER=y \
		CONFIG_IP6_NF_NAT=y \
		CONFIG_IP6_NF_TARGET_MASQUERADE=y \
		CONFIG_IP6_NF_MANGLE=y \
		CONFIG_IP_VS=y \
		CONFIG_IP_VS_NFCT=y \
		CONFIG_IP_VS_PROTO_TCP=y \
		CONFIG_IP_VS_PROTO_UDP=y \
		CONFIG_IP_VS_RR=y \
		CONFIG_NETFILTER_NETLINK=y \
		CONFIG_NF_TABLES=y \
		CONFIG_NF_TABLES_INET=y \
		CONFIG_NFT_NAT=y \
		CONFIG_NFT_MASQ=y \
		CONFIG_NFT_CT=y \
		CONFIG_NFT_COMPAT=y \
		CONFIG_CGROUP_BPF=y \
		CONFIG_CGROUP_PERF=y \
		CONFIG_NET_SCHED=y \
		CONFIG_NET_CLS_BPF=y
	ok "applied Docker defconfig options"
}

# ============================================================= Custom patches

_apply_patch_dir() {
	local dir=$1 applied=0 p
	[ -d "$dir" ] || return 0
	while IFS= read -r p; do
		[ -f "$p" ] || continue
		( cd "$KERNEL_DIR" && apply_patch "$p" 1 ) \
			|| die "custom patch failed: ${p}"
		applied=$((applied + 1))
	done < <(find "$dir" -maxdepth 1 -type f -name '*.patch' 2>/dev/null | sort)
	return 0
}

custom_patches_apply() {
	local stage=${1:-post}
	local dir=${CUSTOM_PATCH_DIR:-}
	local urls=${CUSTOM_PATCH_URLS:-}

	if [ -n "$dir" ]; then
		case "$dir" in
			/*) ;;
			*)  dir="${REPO_ROOT}/${dir}" ;;
		esac
		if [ ! -d "$dir" ]; then
			warn "CUSTOM_PATCH_DIR '${dir}' does not exist; skipping"
		else
			group "Applying custom patches (${stage})"
			if [ "$stage" = "pre" ]; then
				_apply_patch_dir "${dir}/pre"
			else
				_apply_patch_dir "$dir"
				_apply_patch_dir "${dir}/post"
			fi
			endgroup
		fi
	fi

	if [ "$stage" = "post" ] && [ -n "$urls" ]; then
		group "Applying custom patch URLs"
		local dl_dir="${WORKSPACE}/custom-patches"
		mkdir -p "$dl_dir"
		local u idx=0 fname
		for u in $(printf '%s' "$urls" | tr ',\n' '  '); do
			[ -n "$u" ] || continue
			idx=$((idx + 1))
			fname=$(printf '%02d-%s' "$idx" "$(basename "${u%%\?*}")")
			case "$fname" in *.patch|*.diff) ;; *) fname="${fname}.patch" ;; esac
			fetch "$u" "${dl_dir}/${fname}"
			( cd "$KERNEL_DIR" && apply_patch "${dl_dir}/${fname}" 1 ) \
				|| die "custom patch URL failed: ${u}"
		done
		endgroup
	fi
}

# ======================================================================== KPM

# SukiSU-Nova's Kernel Patch Module support needs a post-link step: the
# patch_linux tool rewrites the built Image and emits oImage.
kpm_patch_image() {
	local image=$1
	group "Applying KPM (patch_linux)"
	local dir tool
	dir=$(sukisu_patch_dir)
	tool="${dir}/kpm/patch_linux"
	[ -f "$tool" ] || die "kpm/patch_linux not found in ${SUKISU_PATCH_REPO}"
	chmod +x "$tool"
	( cd "$(dirname "$image")" && "$tool" "$(basename "$image")" ) \
		|| die "patch_linux failed"
	local out
	out="$(dirname "$image")/oImage"
	[ -f "$out" ] || die "patch_linux did not produce oImage"
	mv -f "$out" "$image"
	ok "KPM applied to $(basename "$image")"
	summary "| KPM | applied |"
	endgroup
}

# --------------------------------------------------------------------- main ---

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		susfs)        susfs_apply ;;
		path_umount)  path_umount_apply ;;
		hide_stuff)   hide_stuff_apply ;;
		hooks)        hooks_patch_apply ;;
		insn_include) arm64_insn_include_fix ;;
		big_literal)  arm64_big_literal_fix ;;
		weak_alias)   arm64_weak_alias_fix ;;
		vendor_werror) vendor_werror_strip ;;
		cpuidle)      cpuidle_menu_signature_fix ;;
		mmc_bkops)    mmc_bkops_helper_fix ;;
		modversions_crc) modversions_weak_crc_fix ;;
		bbg)              bbg_apply ;;
		container_cgroup) container_cgroup_patch_apply ;;
		custom_pre)       custom_patches_apply pre ;;
		custom_post)      custom_patches_apply post ;;
		kpm)              kpm_patch_image "$2" ;;
		all)
			# Pure source-compatibility fix with no KSU/SUSFS dependency, so it
			# runs before anything that rewrites fs/ or arch/arm64.
			arm64_insn_include_fix
			arm64_big_literal_fix
			arm64_weak_alias_fix
			vendor_werror_strip
			modversions_weak_crc_fix
			cpuidle_menu_signature_fix
			mmc_bkops_helper_fix

			custom_patches_apply pre

			# Order matters and this is the tested one (4.19 + SukiSU builtin
			# + SUSFS 1.5.5, no rejects):
			#   path_umount and the hook patches both key off textual anchors
			#   in files that SUSFS later rewrites, so they go first.
			if is_true "${ENABLE_PATH_UMOUNT:-false}"; then path_umount_apply; fi

			# Driven by the *resolved* hook mode, not the raw setting, so that
			# KSU_HOOK_MODE=auto on a pre-GKI kernel still gets its hooks
			# patched in rather than only getting the Kconfig symbol set.
			if [ "${KSU_VARIANT:-none}" != "none" ] &&
			   [ "${KSU_HOOK_MODE_RESOLVED:-}" = "manual" ]; then
				hooks_patch_apply
			fi

			if is_true "${ENABLE_SUSFS:-false}";      then susfs_apply;      fi
			if is_true "${ENABLE_HIDE_STUFF:-false}"; then hide_stuff_apply; fi
			if is_true "${ENABLE_BBG:-false}";        then bbg_apply;        fi
			if { is_true "${ENABLE_LXC:-false}" || is_true "${ENABLE_DOCKER:-false}"; } &&
			   is_true "${ENABLE_CONTAINER_CGROUP_PATCH:-true}"; then
				container_cgroup_patch_apply
			fi

			custom_patches_apply post
			;;
		*) die "unknown patch step '$1'" ;;
	esac
fi
