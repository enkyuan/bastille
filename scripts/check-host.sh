#!/bin/bash
# Bastille / Microvisor, Stage A1. Save this as scripts/check-host.sh.
# Run with: bash scripts/check-host.sh
# This checks development tools and SDK declarations. It does not create a VM.
# Source of the GIC API names: Apple's Hypervisor.framework documentation:
# https://developer.apple.com/documentation/hypervisor/gic-functions
set -Eeuo pipefail

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || fail "Missing command: $1"
}

[[ "$(uname -s)" == Darwin ]] || fail "Run this on macOS, outside a Linux VM or container."
[[ "$(uname -m)" == arm64 ]] || fail "Run a native Apple Silicon terminal, outside Rosetta."

for bastille_tool in sw_vers sysctl xcode-select xcrun brew pkg-config python3; do
    require_command "$bastille_tool"
done

bastille_os_version="$(sw_vers -productVersion)"
bastille_os_major="${bastille_os_version%%.*}"
[[ "$bastille_os_major" =~ ^[0-9]+$ ]] || fail "Unexpected macOS version: $bastille_os_version"
[[ "$bastille_os_major" -ge 15 ]] || fail "macOS 15 or newer is required."
[[ "$(sysctl -n kern.hv_support)" == 1 ]] || fail "Hypervisor support is unavailable."

bastille_sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
bastille_sdk_major="${bastille_sdk_version%%.*}"
[[ "$bastille_sdk_major" =~ ^[0-9]+$ ]] || fail "Unexpected SDK version: $bastille_sdk_version"
[[ "$bastille_sdk_major" -ge 15 ]] || fail "Select a macOS 15 or newer SDK."

bastille_sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
bastille_host_cc="$(xcrun --sdk macosx --find clang)"
bastille_make="$(xcrun --find make)"
bastille_codesign="$(xcrun --find codesign)"
bastille_dtc_prefix="$(brew --prefix dtc)"
bastille_llvm_prefix="$(brew --prefix llvm)"
bastille_lld_prefix="$(brew --prefix lld)"

# Resolve paths relative to the script, so the current directory does not matter.
bastille_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bastille_check_dir="$bastille_root/build/host-check"
mkdir -p "$bastille_check_dir"
bastille_report="$bastille_check_dir/report.txt"
: > "$bastille_report"

note() {
    printf '%s\n' "$*" | tee -a "$bastille_report"
}

run() {
    "$@" 2>&1 | tee -a "$bastille_report"
}

trap 'printf "FAIL: check stopped at line %s. See the diagnostic above.\n" "$LINENO" >&2' ERR

note "Bastille host check: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
note "Host: Darwin arm64; macOS $bastille_os_version; kern.hv_support=1"
note "SDK: $bastille_sdk_version ($bastille_sdk_path)"
note "Developer directory: $(xcode-select -p)"
note "Apple host compiler: $bastille_host_cc"
run "$bastille_host_cc" --version
note "Make: $bastille_make"
run "$bastille_make" --version
note "Code signing tool: $bastille_codesign"
note "Homebrew: $(command -v brew)"
run brew --version
note "dtc / libfdt prefix: $bastille_dtc_prefix"
run "$bastille_dtc_prefix/bin/dtc" --version
note "Guest compiler: $bastille_llvm_prefix/bin/clang"
run "$bastille_llvm_prefix/bin/clang" --version
note "Guest binary converter: $bastille_llvm_prefix/bin/llvm-objcopy"
run "$bastille_llvm_prefix/bin/llvm-objcopy" --version
note "Guest ELF linker: $bastille_lld_prefix/bin/ld.lld"
run "$bastille_lld_prefix/bin/ld.lld" --version
note "pkg-config: $(command -v pkg-config)"
run pkg-config --version
note "Python: $(command -v python3)"
run python3 --version

bastille_cflags=(
    -std=c11 -Wall -Wextra -Werror -pedantic -g
    -arch arm64 -mmacosx-version-min=15.0
    -isysroot "$bastille_sdk_path"
)

# Referencing these names checks declarations and deployment-target availability.
# This source is only syntax-checked: it never executes or creates a VM.
cat > "$bastille_check_dir/hvf-sdk-check.c" <<'C'
#include <Hypervisor/Hypervisor.h>
#include <Hypervisor/hv_gic.h>
#include <Hypervisor/hv_gic_config.h>
#include <Hypervisor/hv_gic_parameters.h>
#include <os/object.h>

int main(void)
{
    (void)hv_vm_config_create;
    (void)hv_vm_config_get_el2_enabled;
    (void)hv_vm_config_set_el2_enabled;
    (void)hv_vm_create;
    (void)hv_vm_destroy;
    (void)hv_vm_map;
    (void)hv_vm_unmap;
    (void)hv_gic_config_create;
    (void)hv_gic_config_set_distributor_base;
    (void)hv_gic_config_set_redistributor_base;
    (void)hv_gic_create;
    (void)hv_gic_get_distributor_size;
    (void)hv_gic_get_distributor_base_alignment;
    (void)hv_gic_get_redistributor_region_size;
    (void)hv_gic_get_redistributor_size;
    (void)hv_gic_get_redistributor_base_alignment;
    (void)hv_gic_get_spi_interrupt_range;
    (void)hv_gic_get_intid;
    (void)hv_gic_get_redistributor_base;
    (void)hv_vcpu_create;
    (void)hv_vcpu_destroy;
    (void)hv_vcpu_set_sys_reg;
    (void)hv_vcpu_get_sys_reg;
    (void)hv_vcpu_get_reg;
    (void)HV_SYS_REG_MPIDR_EL1;
    (void)HV_REG_PC;
    (void)HV_GIC_INT_EL1_VIRTUAL_TIMER;
    (void)HV_GIC_INT_EL1_PHYSICAL_TIMER;
    return 0;
}
C

note "Checking Hypervisor / GIC declarations with the macOS 15.0 deployment target..."
run "$bastille_host_cc" "${bastille_cflags[@]}" \
    -fsyntax-only "$bastille_check_dir/hvf-sdk-check.c"
note "PASS: required Hypervisor and GIC declarations are available."

# libfdt is used later to construct the Linux device tree. Check its headers,
# ARM64 linkage, and runtime loading now. This program needs no HV entitlement.
cat > "$bastille_check_dir/fdt-check.c" <<'C'
#include <libfdt.h>
#include <stdio.h>

int main(void)
{
    _Alignas(8) struct fdt_header header = {0};
    int result = fdt_check_header(&header);

    if (result != -FDT_ERR_BADMAGIC) {
        fprintf(stderr,
                "fdt_check_header returned %d (%s); expected %d (%s)\n",
                result, fdt_strerror(result),
                -FDT_ERR_BADMAGIC, fdt_strerror(-FDT_ERR_BADMAGIC));
        return 1;
    }
    return 0;
}
C

note "Checking libfdt headers and native ARM64 linkage..."
run "$bastille_host_cc" "${bastille_cflags[@]}" -MMD -MP \
    -MF "$bastille_check_dir/fdt-check.d" \
    -I "$bastille_dtc_prefix/include" \
    "$bastille_check_dir/fdt-check.c" \
    -L "$bastille_dtc_prefix/lib" "-Wl,-rpath,$bastille_dtc_prefix/lib" \
    -lfdt -o "$bastille_check_dir/fdt-check"
run "$bastille_check_dir/fdt-check"
note "PASS: libfdt builds, links, and runs as ARM64."

note "PASS: host checks complete."
note "This does not yet validate VM creation, GIC creation, or entitlements."
note "Next: implement and run the signed tools/hvf_probe.c lifecycle probe."
note "Report: $bastille_report"

