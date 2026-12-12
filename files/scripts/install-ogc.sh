#!/usr/bin/env bash
set -euo pipefail

kernel_dir=/tmp/ogc-kernel-rpms
common_dir=/tmp/ogc-common
extra_dir=/tmp/ogc-extra
nvidia_dir=/tmp/ogc-nvidia

find_rpm() {
    local directory="$1" pattern="$2"
    find "$directory" -maxdepth 2 -type f -name "$pattern" -print -quit
}

select_kernel() {
    local kernel_rpms=("$kernel_dir"/kernel-core-*.rpm)
    (( ${#kernel_rpms[@]} == 1 )) || {
        echo "Expected one kernel-core RPM in $kernel_dir" >&2
        exit 1
    }
    kernel="$(rpm -qp --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}' "${kernel_rpms[0]}")"
    v4l2="$(find_rpm "$common_dir/kmods" "kmod-v4l2loopback-${kernel}-*.rpm")"
    kvmfr="$(find_rpm "$extra_dir/kmods" "kmod-kvmfr-${kernel}-*.rpm")"
    nvidia="$(find_rpm "$nvidia_dir/kmods" "kmod-nvidia-${kernel}-*.rpm")"
    [[ -n "$v4l2" && -n "$kvmfr" && -n "$nvidia" ]]
}

current_kernel_rpm=("$kernel_dir"/kernel-core-*.rpm)
(( ${#current_kernel_rpm[@]} == 1 ))
kernel="$(rpm -qp --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}' "${current_kernel_rpm[0]}")"
kernel_arch="$(rpm -qp --queryformat '%{ARCH}' "${current_kernel_rpm[0]}")"
fedora_version="$(rpm -E '%fedora')"
if [[ "$kernel" != *".fc${fedora_version}."* ]]; then
    echo "OGC kernel $kernel does not match Fedora $fedora_version" >&2
    exit 1
fi

if ! select_kernel; then
    echo "No complete signed module set for OGC kernel $kernel; checking versioned images and older patches" >&2
    if [[ ! "$kernel" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)- ]]; then
        echo "Cannot determine kernel patch from $kernel" >&2
        exit 1
    fi
    original_kernel="$kernel"
    kernel_series="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
    first_patch=$(( 10#${BASH_REMATCH[3]} ))
    for tool in skopeo jq; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            dnf5 install -y "$tool"
        fi
    done

    # Versioned akmods tags retain older kernel builds; the rolling ogc-45
    # tags contain only one build each. Require the same full kver in all three.
    tag_prefix="ogc-${fedora_version}-${kernel_series}."
    tag_suffix=".$kernel_arch"
    common_tags="$(skopeo list-tags docker://ghcr.io/ublue-os/akmods | jq -r --arg prefix "$tag_prefix" --arg suffix "$tag_suffix" '.Tags[] | select(startswith($prefix) and endswith($suffix))' | sort -Vr)"
    extra_tags="$(skopeo list-tags docker://ghcr.io/ublue-os/akmods-extra | jq -r --arg prefix "$tag_prefix" --arg suffix "$tag_suffix" '.Tags[] | select(startswith($prefix) and endswith($suffix))')"
    nvidia_tags="$(skopeo list-tags docker://ghcr.io/ublue-os/akmods-nvidia-open | jq -r --arg prefix "$tag_prefix" --arg suffix "$tag_suffix" '.Tags[] | select(startswith($prefix) and endswith($suffix))')"
    declare -A extra_available nvidia_available
    while IFS= read -r tag; do [[ -z "$tag" ]] || extra_available["$tag"]=1; done <<< "$extra_tags"
    while IFS= read -r tag; do [[ -z "$tag" ]] || nvidia_available["$tag"]=1; done <<< "$nvidia_tags"
    fallback_root="$(mktemp -d /tmp/ogc-fallback.XXXXXX)"
    trap 'rm -rf -- "$fallback_root"' EXIT
    found=0
    for (( patch = first_patch; patch >= 0; patch-- )); do
        patch_version="$kernel_series.$patch"
        patch_tag_prefix="ogc-${fedora_version}-${patch_version}-ogc"
        while IFS= read -r candidate; do
            [[ "$candidate" == "$patch_tag_prefix"* ]] || continue
            if (( patch == first_patch )) && [[ "$candidate" != "ogc-${fedora_version}-${original_kernel}" ]]; then
                continue
            fi
            [[ -n "${extra_available[$candidate]:-}" && -n "${nvidia_available[$candidate]:-}" ]] || continue
            find "$fallback_root" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
            for target in akmods akmods-extra akmods-nvidia-open; do
                image_dir="$fallback_root/$target-image"
                mkdir -p "$image_dir" "$fallback_root/$target"
                skopeo copy "docker://ghcr.io/ublue-os/$target:$candidate" "dir:$image_dir"
                jq -r '.layers[].digest | sub("^sha256:"; "")' "$image_dir/manifest.json" |
                    while IFS= read -r layer; do
                        tar -xf "$image_dir/$layer" -C "$fallback_root/$target"
                    done
            done
            kernel_dir="$fallback_root/akmods/kernel-rpms"
            common_dir="$fallback_root/akmods/rpms"
            extra_dir="$fallback_root/akmods-extra/rpms"
            nvidia_dir="$fallback_root/akmods-nvidia-open/rpms"
            if [[ "$(rpm -qp --queryformat '%{VERSION}.%{ARCH}' "$kernel_dir"/kernel-core-*.rpm)" != "$patch_version.$kernel_arch" ]]; then
                echo "Unexpected kernel version or architecture in $candidate" >&2
                exit 1
            fi
            if select_kernel; then
                found=1
                echo "Using OGC kernel $kernel from $candidate" >&2
                break
            fi
            echo "No complete signed module set for OGC kernel $kernel" >&2
        done <<< "$common_tags"
        (( found )) && break
        echo "No complete OGC module set for patch $patch_version" >&2
    done
    if (( ! found )); then
        echo "No complete OGC module set through $kernel_series.0" >&2
        exit 1
    fi
fi

# Kernel RPM triggers normally generate an initramfs before the modules exist.
for hook in 05-rpmostree.install 50-dracut.install; do
    if [[ -f "/usr/lib/kernel/install.d/$hook" ]]; then
        mv "/usr/lib/kernel/install.d/$hook" "/usr/lib/kernel/install.d/$hook.ogc-backup"
        printf '#!/bin/sh\nexit 0\n' > "/usr/lib/kernel/install.d/$hook"
        chmod +x "/usr/lib/kernel/install.d/$hook"
    fi
done

for package in kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra kernel-tools kernel-tools-libs; do
    if rpm -q "$package" >/dev/null 2>&1; then
        rpm -e --nodeps "$package"
    fi
done
rm -rf /usr/lib/modules

dnf5 install -y "$kernel_dir"/kernel-[0-9]*.rpm \
    "$kernel_dir"/kernel-core-*.rpm \
    "$kernel_dir"/kernel-modules-*.rpm \
    "$kernel_dir"/kernel-devel-*.rpm

addons="$(find_rpm "$common_dir/ublue-os" 'ublue-os-akmods-addons-*.rpm')"
kvmfr_common="$(find_rpm "$extra_dir/extra" 'kvmfr-*.rpm')"
if [[ -z "$addons" || -z "$kvmfr_common" ]]; then
    echo "Missing akmods support or kvmfr userspace RPM" >&2
    exit 1
fi
dnf5 install -y "$addons"
dnf5 install -y "$v4l2" "$kvmfr_common" "$kvmfr"

IMAGE_NAME=SKIP_PACKAGE_INSTALL AKMODNV_PATH="$nvidia_dir" MULTILIB=0 \
    bash "$nvidia_dir/ublue-os/nvidia-install.sh"

for hook in 05-rpmostree.install 50-dracut.install; do
    if [[ -f "/usr/lib/kernel/install.d/$hook.ogc-backup" ]]; then
        mv -f "/usr/lib/kernel/install.d/$hook.ogc-backup" "/usr/lib/kernel/install.d/$hook"
    fi
done

DRACUT_NO_XATTR=1 dracut --no-hostonly --kver "$kernel" --reproducible \
    -f "/usr/lib/modules/$kernel/initramfs.img"
chmod 0600 "/usr/lib/modules/$kernel/initramfs.img"

for module in kvmfr v4l2loopback nvidia; do
    module_file="$(modinfo -k "$kernel" -n "$module")"
    signer="$(modinfo -F signer "$module_file")"
    if [[ -z "$signer" ]]; then
        echo "Unsigned kernel module: $module_file" >&2
        exit 1
    fi
    printf '%s: %s (%s)\n' "$module" "$module_file" "$signer"
done

# bootc installs the kernel from /usr/lib/modules; the RPM's /boot files must
# not be carried into the image or copied onto an installed system.
find /boot -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
