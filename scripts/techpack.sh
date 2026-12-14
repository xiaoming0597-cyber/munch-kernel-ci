#!/usr/bin/env bash
# Graft a vendor techpack subtree into a kernel tree that ships none.
#
# Why this exists: MiCode's OSS drops are not uniform. `munch-s-oss` is the
# exact 4.19.157 source this phone's /vendor modules were compiled against, so
# it is the only tree whose struct layouts and symbol CRCs match those modules
# byte for byte -- but Xiaomi stripped `techpack/` from it, leaving `stub/`
# alone, while the shipped boot.img demonstrably links the full Qualcomm
# display stack (kallsyms carries dsi_display_*, and the image embeds WARN
# paths such as techpack/display/rotator/sde_rotator_core.c). Building it
# as-is dies at link time:
#
#   ld.lld: error: undefined symbol: dsi_display_get_disp_param
#   >>> referenced by drm_sysfs.c:277 (drivers/gpu/drm/drm_sysfs.o)
#
# The same vendor generation ships *with* techpack in sibling drops: alioth
# (K40 / POCO F3, same SM8250 "kona" display controller) at 4.19.113 keeps
# techpack/{display,video,camera}. techpack/Kbuild discovers its subdirectories
# with `find`, and techpack/display/Makefile gates everything on
# CONFIG_ARCH_KONA + techpack/display/config/konadisp.conf, so dropping the
# directory in is sufficient -- no Makefile or Kbuild edit is required, and the
# rest of the tree (and therefore the module ABI) stays exactly stock.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORKSPACE=${WORKSPACE:?WORKSPACE must be set}
KERNEL_DIR="${WORKSPACE}/android-kernel"

# TECH_PACK_DIRS: space separated subdirectories of techpack/ to graft.
TECH_PACK_DIRS=${TECH_PACK_DIRS:-display}

if [ -z "${TECHPACK_FROM:-}" ]; then
	exit 0
fi

group "Grafting techpack/${TECH_PACK_DIRS// /,} from ${TECHPACK_FROM}"

ref=${TECHPACK_REF:-master}
repo=${TECHPACK_FROM}
case "$repo" in
	http*|git@*) ;;
	*) repo="https://github.com/${repo}" ;;
esac

[ -d "$KERNEL_DIR/techpack" ] || die "${KERNEL_DIR}/techpack does not exist -- is this a kona tree?"

# Already present and non-empty (a tree that keeps its own techpack): leave it
# alone, the graft is only a repair for stripped drops.
missing=()
for d in $TECH_PACK_DIRS; do
	if [ -f "$KERNEL_DIR/techpack/$d/Makefile" ]; then
		info "techpack/${d} already present, keeping the tree's own copy"
	else
		missing+=("$d")
	fi
done
if [ ${#missing[@]} -eq 0 ]; then
	endgroup
	exit 0
fi

src="${WORKSPACE}/techpack-src"
rm -rf "$src"
# Partial clone + sparse checkout: techpack/ is ~20k files across camera and
# video, and only the directories in TECH_PACK_DIRS are ever compiled here.
retry 3 git clone -q --depth=1 --filter=blob:none --sparse \
	-b "$ref" "$repo" "$src" \
	|| die "failed to clone ${repo} @ ${ref} for the techpack graft"
paths=()
for d in "${missing[@]}"; do paths+=("techpack/${d}"); done
retry 3 git -C "$src" sparse-checkout set "${paths[@]}" \
	|| die "sparse-checkout of ${paths[*]} failed"

grafted=()
for d in "${missing[@]}"; do
	[ -d "$src/techpack/$d" ] || die "${repo} @ ${ref} has no techpack/${d}"
	# Copy, never delete: `stub/` stays where the tree put it and techpack/Kbuild
	# keeps discovering whatever else is already there.
	mkdir -p "$KERNEL_DIR/techpack/$d"
	cp -a "$src/techpack/$d/." "$KERNEL_DIR/techpack/$d/"
	grafted+=("$d")
	ok "techpack/${d}: $(find "$KERNEL_DIR/techpack/$d" -type f | wc -l) files"
done

# --- donor/target API reconciliation -------------------------------------
#
# A sibling drop is not a drop-in: `techpack/display` calls back into the rest
# of the tree, and Xiaomi's own core files differ per device. Each entry below
# is a symbol the donor references that this tree does not define, with the
# stock equivalent it must use instead. Grafting without this dies at the final
# vmlinux link:
#
#   ld.lld: error: undefined symbol: backlight_device_get_by_type_a
#   >>> referenced by dsi_panel.c:710 (techpack/display/msm/dsi/dsi_panel.o)
#   ld.lld: error: undefined symbol: backlight_device_get_by_type_b
#
# dagu (Mi Pad 5) drives two KTZ8866 backlight controllers, so its
# drivers/video/backlight/backlight.c grew get_by_type_a/_b variants that pick
# the device by name ("KTZ8866A"/"KTZ8866B"). munch has one controller and the
# stock tree only ships backlight_device_get_by_type(), which is exactly the
# lookup those two variants perform. The a/b paths are only ever reached when a
# panel DT node asks for dual backlight, which munch's never does, so mapping
# both to the stock helper is behaviour-preserving here.
reconcile_graft_apis() {
	local f="$KERNEL_DIR/techpack/display/msm/dsi/dsi_panel.c"

	[ -f "$f" ] || return 0
	grep -q 'backlight_device_get_by_type_[ab]' "$f" || return 0

	sed -i -e 's/backlight_device_get_by_type_a(/backlight_device_get_by_type(/g' \
		-e 's/backlight_device_get_by_type_b(/backlight_device_get_by_type(/g' "$f"

	if grep -q 'backlight_device_get_by_type_[ab]' "$f"; then
		die "could not map the donor's dual-backlight lookups onto this tree's backlight_device_get_by_type()"
	fi
	ok "dsi_panel.c: dual-backlight lookups mapped to backlight_device_get_by_type()"
}
reconcile_graft_apis

# The tree's own Kbuild is what actually includes the grafted directories, and
# every Xiaomi 4.19 drop we have seen ships the identical file. Refuse to
# continue if a future tree has a Kbuild that would silently ignore the graft,
# because the symptom of that is a build that links and a phone that shows
# nothing at all.
if ! grep -q 'techpack-dirs' "$KERNEL_DIR/techpack/Kbuild"; then
	die "${KERNEL_DIR}/techpack/Kbuild does not enumerate subdirectories; the graft would be ignored"
fi
if ! grep -q 'techpack' "$KERNEL_DIR/Makefile"; then
	die "${KERNEL_DIR}/Makefile does not descend into techpack/; the graft would be ignored"
fi

export_env TECHPACK_GRAFTED "${grafted[*]}"
export_env TECHPACK_GRAFT_REF "${repo##*/}@${ref}"
summary "| techpack | grafted \`${grafted[*]}\` from \`${repo##*/}@${ref}\` |"
ok "techpack graft complete"
endgroup
