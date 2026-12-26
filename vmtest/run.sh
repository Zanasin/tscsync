#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Test tscsync.efi in QEMU/OVMF VMs without installing anything on the host.
# Needs podman and /dev/kvm. Builds first: make all test.
# Where /dev/kvm is not open to everyone (often 0660 root:kvm), it also needs
# membership in the host kvm group, and rootless podman then gets
# --group-add keep-groups (crun only), without which qemu cannot open it.
# The repository is mounted read-only; SELinux relabeling is disabled so the
# container cannot change any host file.
#
#   vmtest/run.sh                 default unsigned-OVMF suite
#   vmtest/run.sh --secure-boot   opt-in SB smokes (see vmtest/README-secboot.md)
#   vmtest/run.sh --hibernate     opt-in: a Linux guest hibernates and resumes
#                                 (adds a kernel to the image, about 200 MB)
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)

if [ "${1:-}" = "--secure-boot" ] || [ "${1:-}" = "--secboot" ]; then
	exec bash "$here/vmtest/run-secboot.sh"
fi

host=
[ -e /.flatpak-info ] && host="flatpak-spawn --host"
podman="$host podman"
keep_groups=
case $($host stat -c %a /dev/kvm 2>/dev/null || echo 0) in
*[67]) ;;	# rw for everyone: no group needed
*) keep_groups="--group-add keep-groups" ;;
esac

make -C "$here" all test >/dev/null
$podman build -q -t localhost/tscsync-vmtest -f "$here/vmtest/Containerfile" "$here/vmtest"
if [ "${1:-}" != "--hibernate" ]; then
	$podman run --rm --device /dev/kvm $keep_groups --security-opt label=disable \
		-v "$here:/work:ro" localhost/tscsync-vmtest bash /work/vmtest/run-in-container.sh
else
	$podman build -q -t localhost/tscsync-vmtest-hibernate \
		-f "$here/vmtest/hibernate/Containerfile" "$here/vmtest/hibernate"
	$podman run --rm --device /dev/kvm $keep_groups --security-opt label=disable \
		-v "$here:/work:ro" localhost/tscsync-vmtest-hibernate \
		bash /work/vmtest/hibernate/run-in-container.sh
fi
