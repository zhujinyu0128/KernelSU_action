#!/usr/bin/env bash
# Prepare the defconfig and compile the kernel.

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

DEFCONFIG_PATH="${KERNEL_DIR}/arch/${ARCH}/configs/${KERNEL_CONFIG}"

# ------------------------------------------------------------- defconfig ---

prepare_defconfig() {
	group "Preparing defconfig"
	[ -f "$DEFCONFIG_PATH" ] \
		|| die "defconfig not found: arch/${ARCH}/configs/${KERNEL_CONFIG}
       Available: $(ls "${KERNEL_DIR}/arch/${ARCH}/configs/" | head -20 | tr '\n' ' ')"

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

	# Overlayfs backs KernelSU's module mounts and system-partition writes.
	is_true "${ADD_OVERLAYFS_CONFIG:-false}" && kconf_enable "$DEFCONFIG_PATH" CONFIG_OVERLAY_FS

	# Kept as a standalone switch for kernels that need kprobes for their own
	# reasons, independent of the hook mode.
	if is_true "${ADD_KPROBES_CONFIG:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_MODULES=y CONFIG_KPROBES=y CONFIG_HAVE_KPROBES=y CONFIG_KPROBE_EVENTS=y
	fi

	if is_true "${DISABLE_LTO:-false}"; then
		kconf_set_many "$DEFCONFIG_PATH" \
			CONFIG_LTO=n CONFIG_LTO_CLANG=n CONFIG_LTO_CLANG_FULL=n \
			CONFIG_LTO_CLANG_THIN=n CONFIG_THINLTO=n CONFIG_LTO_NONE=y
	fi

	is_true "${DISABLE_CC_WERROR:-false}" && kconf_disable "$DEFCONFIG_PATH" CONFIG_CC_WERROR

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
	# tree appends "-dirty" as soon as any patch above touches a tracked file.
	if [ -n "${KERNEL_NAME:-}" ]; then
		kconf_set "$DEFCONFIG_PATH" CONFIG_LOCALVERSION "\"-${KERNEL_NAME}\""
		if [ -f "${KERNEL_DIR}/scripts/setlocalversion" ]; then
			sed -i 's/echo "\$res"/echo "\$res"/; s/-dirty//g' "${KERNEL_DIR}/scripts/setlocalversion"
		fi
	fi

	info "defconfig changes:"
	diff -u "${WORKSPACE}/defconfig.orig" "$DEFCONFIG_PATH" | sed -n '4,$p' | sed 's/^/    /' || true
	endgroup
}

# ----------------------------------------------------------------- build ---

make_args() {
	printf '%s' "O=out ARCH=${ARCH}"
	[ -n "${CUSTOM_CMDS:-}" ] && printf ' %s' "$CUSTOM_CMDS"
	[ -n "${EXTRA_CMDS:-}"  ] && printf ' %s' "$EXTRA_CMDS"
	[ -n "${GCC_64:-}"      ] && printf ' %s' "$GCC_64"
	[ -n "${GCC_32:-}"      ] && printf ' %s' "$GCC_32"
	if is_true "${USE_LLVM:-false}"; then
		printf ' LLVM=1 LLVM_IAS=1'
		[ -n "${GCC_64:-}" ] || printf ' CROSS_COMPILE=aarch64-linux-gnu-'
	fi
}

build_kernel() {
	group "Building kernel"
	export PATH="${CLANG_PATH:-}:${PATH}"
	# 第21轮: 默认值 Github-Action / kernelsu-action 会出现在 /proc/version,
	# 是本地检测第二扎眼的暴露点。改成中性值; 原厂风格 host 保持低调。
	export KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-localhost}
	export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-builder}

	# DISABLE_LTO is this action's boolean configuration switch, but several
	# Android kernel trees use the same Make variable for compiler flags (for
	# example, "-fno-lto").  Leaving our value in the environment makes a
	# non-LTO build invoke `clang ... false ...`, treating "false" as an input
	# file.  prepare_defconfig() has already consumed the action setting, so let
	# Kbuild own the name from this point on.
	unset DISABLE_LTO

	# Custom manager signature, when the user builds their own manager APK.
	if [ -n "${KSU_EXPECTED_SIZE:-}" ] && [ -n "${KSU_EXPECTED_HASH:-}" ]; then
		export KSU_EXPECTED_SIZE KSU_EXPECTED_HASH
		info "using custom manager signature (size=${KSU_EXPECTED_SIZE})"
	fi

	local cc="clang" args
	args=$(make_args)
	if is_true "${ENABLE_CCACHE:-true}" && command -v ccache >/dev/null; then
		cc="ccache clang"
		export CCACHE_DIR="${CCACHE_DIR:-${WORKSPACE}/.ccache}"
		info "ccache enabled (dir: ${CCACHE_DIR})"
	fi

	cd "$KERNEL_DIR"

	# --- OP7 round 18: SUSFS supercall inline hook in kernel/reboot.c ------
	# Nova v3 dispatches ALL supercalls through ksu_handle_sys_reboot().  With
	# SUSFS enabled, Kconfig forbids the KSU syscall-table backend, so the
	# susfs4ksu patch is expected to place an inline hook inside
	# SYSCALL_DEFINE4(reboot, ...).  The kernel-4.14 / v1.5.5 patch only
	# touches kernel/sys.c (uname spoofing) and has NO reboot.c hunk, which
	# is why round 16 booted fine but the manager stayed "not installed"
	# (the supercall never reached the driver).  Port the hunk from
	# susfs4ksu's GKI (shiba) patch.  Guarded by CONFIG_KSU_SUSFS and
	# idempotent, so re-runs on the same tree are harmless.
	#
	# OP7_R19: SKIP this injection. Round 19 enables KSU's own
	# CONFIG_KSU_TAMPER_SYSCALL_TABLE backend (see scripts/patches.sh 2c),
	# whose hook_aarch64_reboot() already calls ksu_handle_sys_reboot() and
	# then falls through to the real sys_reboot(). Keeping the inline hook
	# would make every supercall be processed TWICE. The marker written by
	# the round-19 sucompat.c patch is used as the switch.
	local reboot_c="${KERNEL_DIR}/kernel/reboot.c"
	local r19_marker="${KERNEL_DIR}/${KSU_DIR:-KernelSU}/kernel/feature/sucompat.c"
	if [ -f "$reboot_c" ] && ! grep -q 'OP7_R18_REBOOT_SUPERCALL' "$reboot_c" \
		&& ! { [ -f "$r19_marker" ] && grep -q 'OP7_R19_SUCOMPAT' "$r19_marker"; }; then
		python3 - "$reboot_c" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
    s = f.read()

marker = "SYSCALL_DEFINE4(reboot,"
i = s.find(marker)
if i < 0:
    sys.exit("OP7_R18: cannot find SYSCALL_DEFINE4(reboot, ...)")
j = s.find("{", i)
if j < 0:
    sys.exit("OP7_R18: cannot find reboot syscall body")

block = (
    "\n\t/* OP7_R18_REBOOT_SUPERCALL: forward KernelSU/SUSFS supercalls. */\n"
    "#ifdef CONFIG_KSU_SUSFS\n"
    "\t{\n"
    "\t\textern int ksu_handle_sys_reboot(int, int, unsigned int,\n"
    "\t\t\t\t\t       void __user **);\n"
    "\t\tif (!ksu_handle_sys_reboot(magic1, magic2, cmd, &arg))\n"
    "\t\t\treturn 0;\n"
    "\t}\n"
    "#endif\n"
)
s = s[:j + 1] + block + s[j + 1:]
with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
    f.write(s)
print("OP7_R18: injected reboot.c supercall hook")
PY
		warn "injected SUSFS kernel/reboot.c supercall hook (round 18)"
	fi

	# --- OnePlus 7 Pro / 4.14 non-GKI compatibility fixes --------------------
	# SukiSU-Nova v3's kernel_includes.h includes <linux/static_call.h>
	# unconditionally (a 5.9+ header) but uses no static_call API at all.
	# Provide an empty shim so the 4.14 tree compiles.
	if [ ! -f "${KERNEL_DIR}/include/linux/static_call.h" ]; then
		printf '#ifndef __LINUX_STATIC_CALL_H\n#define __LINUX_STATIC_CALL_H\n#endif\n' \
			> "${KERNEL_DIR}/include/linux/static_call.h"
		warn "added empty static_call.h shim for 4.14"
	fi

	# The fuzz-applied susfs4ksu v1.5.5 patch injects an inotify_mark_user_mask()
	# call into fs/notify/fdinfo.c, but that helper only exists in 5.x kernels
	# and is not defined in this 4.14 tree. Restore the pristine file; the
	# dropped block is only the SUS_MOUNT fdinfo display tweak, not root.
	if git -C "$KERNEL_DIR" ls-files --error-unmatch fs/notify/fdinfo.c >/dev/null 2>&1; then
		git -C "$KERNEL_DIR" checkout -- fs/notify/fdinfo.c 2>/dev/null \
			|| warn "could not restore fs/notify/fdinfo.c via git"
		warn "restored fs/notify/fdinfo.c to pristine (dropped incompatible SUSFS SUS_MOUNT block)"
	fi

	# --- SukiSU-Nova v3 x SUSFS v1.5.5 link-time compat ----------------------
	# v3's KSU side calls six SUSFS v2.x helpers that susfs4ksu's 4.14 branch
	# (v1.5.5) never implemented.  Compilation succeeds because the calls are
	# either declared extern or only warn, but the final vmlinux link fails.
	# Append real global definitions to ksu.c (always built into ksu.o) instead
	# of putting static inlines in a header, which would collide with the
	# `extern int ...` declarations in selinux/sepolicy.c.
	local ksuc="${KERNEL_DIR}/drivers/kernelsu/ksu.c"
	if [ -f "$ksuc" ] && ! grep -q 'OP7_SUSFS_V2_COMPAT' "$ksuc"; then
		cat >> "$ksuc" <<'COMPAT_EOF'

/* OP7_SUSFS_V2_COMPAT: symbols expected by SukiSU-Nova v3 but absent from
 * susfs4ksu v1.5.5 (kernel-4.14).  starts_with/ends_with are real string
 * helpers used by adb_root to recognise the adbd path; the rest are v2.x
 * SELinux / sus-path extensions that v1.5.5 has no equivalent for, so they
 * are safe no-ops.  None of these gate the root supercall path.
 *
 * IMPORTANT: all of these must return int.  The call sites live in .c files
 * that ksu.c #includes (adb_root.c, sucompat.c, pkg_observer.c) and they have
 * NO prototypes, so clang emits an implicit `int f()` declaration.  Defining
 * them as bool/void here gives "conflicting types" (round 15 failure). */
#include <linux/string.h>

int susfs_starts_with(const char *str, const char *prefix)
{
	while (*prefix) {
		if (*str++ != *prefix++)
			return 0;
	}
	return 1;
}

int susfs_ends_with(const char *str, const char *suffix)
{
	size_t str_len, suffix_len;

	if (!str || !suffix)
		return 0;
	str_len = strlen(str);
	suffix_len = strlen(suffix);
	if (suffix_len > str_len)
		return 0;
	return !strcmp(str + str_len - suffix_len, suffix);
}

int susfs_set_current_proc_no_su(void) { return 0; }
int susfs_parse_sus_path_app_strings(void) { return 0; }
int susfs_add_sus_type(const char *secctx, u32 type_value) { return 0; }
int susfs_add_sus_avd_allowed_by_type(u32 s_type, u32 t_type, u32 c_type,
				      u32 orig_avd_allowed) { return 0; }
COMPAT_EOF
		warn "appended SUSFS v2.x link-time compat symbols to ksu.c"
	fi

	info "make ${args} ${KERNEL_CONFIG}"
	# shellcheck disable=SC2086
	make -j"$(nproc --all)" CC=clang $args "${KERNEL_CONFIG}" \
		|| die "defconfig generation failed"

	info "make ${args}"
	# shellcheck disable=SC2086
	make -j"$(nproc --all)" CC="$cc" $args \
		|| die "kernel build failed"

	endgroup
}

# --------------------------------------------------------------- verify ---

check_output() {
	group "Checking build output"
	local boot="${OUT}/arch/${ARCH}/boot"
	local image="${boot}/${KERNEL_IMAGE_NAME}"

	[ -f "$image" ] || die "expected kernel image not found: ${image}
       Built files: $(ls "$boot" 2>/dev/null | tr '\n' ' ')
       Check that KERNEL_IMAGE_NAME matches what your kernel produces."

	ok "kernel image: ${KERNEL_IMAGE_NAME} ($(du -h "$image" | cut -f1))"
	export_env CHECK_FILE_IS_OK true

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
