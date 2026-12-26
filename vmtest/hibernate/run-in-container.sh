#!/usr/bin/bash
# SPDX-License-Identifier: MIT
# Runs inside the container (vmtest/run.sh --hibernate). A small Linux guest
# hibernates and resumes in KVM VMs, going through OVMF and the boot loader,
# and so through tscsync, on every resume. Then it boots once more:
# tscsync must still be on with boot/tscsync-hibernate, and off without it.
set -euo pipefail

W=/work
H=$W/vmtest/hibernate
T=$(mktemp -d)
ESP_UUID=1234-ABCD
CYCLES=4		# one more than the hang guard allows
export MTOOLS_SKIP_CHECK=1

# --- guest: kernel and initramfs ---------------------------------------------
KVER=$(ls /lib/modules | head -n1)
cp "/lib/modules/$KVER/vmlinuz" "$T/vmlinuz"

make_initrd() {	# $1 = tscsync.conf, $2 = output
	local r=$2.d b m
	mkdir -p "$r"/{usr/bin,usr/lib64,proc,sys,dev,run,etc,boot,opt,tmp}
	ln -s usr/bin "$r/bin"; ln -s usr/lib64 "$r/lib64"; ln -s usr/lib "$r/lib"; ln -s usr/bin "$r/sbin"
	for b in bash cat sed awk grep sleep seq mkdir ln rm sync dd chmod dirname readlink \
		mount umount mountpoint lsblk blkid swapon blockdev modprobe systemd-escape grub2-editenv; do
		cp -L "$(command -v $b)" "$r/usr/bin/$b"
		ldd "$(command -v $b)" | grep -oE '/[^ ]+\.so[^ ]*' | while read -r m; do
			cp -Ln "$m" "$r/usr/lib64/" 2>/dev/null || true
		done
	done
	for m in fat vfat nls_cp437 nls_ascii nls_iso8859-1 nls_utf8 ext4; do
		modprobe -S "$KVER" --show-depends "$m" 2>/dev/null | awk '$1 == "insmod" { print $2 }'
	done | sort -u | while read -r m; do install -D "$m" "$r/$(realpath "$m" | sed 's|^/||')"; done
	mkdir -p "$r/usr/lib/modules/$KVER"
	cp "/lib/modules/$KVER"/modules.{builtin,order,builtin.modinfo} "$r/usr/lib/modules/$KVER/"
	depmod -b "$r" "$KVER"
	install -m 0755 "$H/init" "$r/init"
	# The real scripts, as installed.
	install -m 0755 "$W/boot/tscsync-report" "$W/boot/tscsync-hibernate" "$r/opt/"
	printf '%s\n' "$1" >"$r/etc/tscsync.conf"
	echo "UUID=$ESP_UUID /boot/efi vfat defaults 0 0" >"$r/etc/fstab"
	(cd "$r" && find . | cpio -o -H newc --quiet | gzip -1) >"$2"
}
make_initrd "LOADER=systemd-boot
ESP=/boot/efi
ESP_UUID=$ESP_UUID
STATE_DIR=/boot/efi/EFI/tscsync" "$T/initrd-driver"
make_initrd "LOADER=grub
ESP=/boot/efi
ESP_UUID=$ESP_UUID
GRUBENV=/boot/grub2/grubenv
EDITENV=/usr/bin/grub2-editenv" "$T/initrd-grub"

# --- disks -------------------------------------------------------------------
cmdline() { echo "console=ttyS0 loglevel=4 rdinit=/init test_mode=$1 test_cycles=$2"; }

make_esp() {	# $1 = directory
	truncate -s 256M "$1/esp.img"
	mkfs.vfat -F 32 -i "${ESP_UUID/-/}" "$1/esp.img" >/dev/null
	mmd -i "$1/esp.img" ::/EFI ::/EFI/BOOT ::/EFI/tscsync
	truncate -s 1536M "$1/swap.img"
	mkswap -q -L testswap "$1/swap.img"
	truncate -s 1M "$1/boot.img"	# replaced for GRUB
}

make_driver() {	# $1 = directory, $2 = mode
	make_esp "$1"
	mmd -i "$1/esp.img" ::/EFI/systemd ::/EFI/systemd/drivers ::/loader ::/loader/entries
	mcopy -i "$1/esp.img" /usr/lib/systemd/boot/efi/systemd-bootx64.efi ::/EFI/BOOT/BOOTX64.EFI
	mcopy -i "$1/esp.img" "$W/build/tscsync-driver.efi" ::/EFI/systemd/drivers/tscsyncx64.efi
	mcopy -i "$1/esp.img" "$T/vmlinuz" "$T/initrd-driver" ::/
	echo mode=measure >"$1/options"
	mcopy -i "$1/esp.img" "$1/options" ::/EFI/tscsync/options
	printf 'timeout 0\ndefault linux.conf\n' >"$1/loader.conf"
	mcopy -i "$1/esp.img" "$1/loader.conf" ::/loader/loader.conf
	set_cmdline_driver "$@" "$CYCLES"
}
set_cmdline_driver() {	# $1 = directory, $2 = mode, $3 = cycles
	printf 'title test\nlinux /vmlinuz\ninitrd /initrd-driver\noptions %s\n' "$(cmdline "$2" "$3")" >"$1/linux.conf"
	mcopy -o -i "$1/esp.img" "$1/linux.conf" ::/loader/entries/linux.conf
}
state_driver() {
	mdir -b -i "$1/esp.img" ::/EFI/tscsync | sed 's|.*/||' | sort | tr '\n' ' '
}

# GRUB with its directory on ext4, so grubenv is not on the ESP.
make_grub() {
	make_esp "$1"
	cat >"$1/embed.cfg" <<'EOG'
search --no-floppy --label --set=root testboot
set prefix=($root)/grub2
set config_directory=$prefix
load_env -f ${config_directory}/grubenv
source ${config_directory}/custom.cfg
source ${config_directory}/linux.cfg
EOG
	grub2-mkstandalone -O x86_64-efi -o "$1/BOOTX64.EFI" \
		--modules="part_gpt part_msdos fat ext2 search search_fs_uuid search_label loadenv chain echo linux test normal configfile" \
		"boot/grub/grub.cfg=$1/embed.cfg" >/dev/null
	mcopy -i "$1/esp.img" "$1/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI
	mcopy -i "$1/esp.img" "$W/build/tscsync.efi" ::/EFI/tscsync/tscsync.efi
	mkdir -p "$1/root/grub2" "$1/root/efi"
	sed "s/@ESP_UUID@/$ESP_UUID/" "$W/boot/custom.cfg.in" >"$1/root/grub2/custom.cfg"
	grub2-editenv "$1/root/grub2/grubenv" create
	grub2-editenv "$1/root/grub2/grubenv" set tscsync_enable=1 tscsync_mode=mode=measure tscsync_pending=0
	cp "$T/vmlinuz" "$T/initrd-grub" "$1/root/"
	truncate -s 256M "$1/boot.img"
	printf 'linux /vmlinuz %s\ninitrd /initrd-grub\nboot\n' "$(cmdline "$2" "$CYCLES")" >"$1/root/grub2/linux.cfg"
	mkfs.ext4 -q -L testboot -d "$1/root" "$1/boot.img"
}
set_cmdline_grub() {
	printf 'linux /vmlinuz %s\ninitrd /initrd-grub\nboot\n' "$(cmdline "$2" "$3")" >"$1/linux.cfg"
	e2fsck -fp "$1/boot.img" >/dev/null || true	# replay the journal
	debugfs -w -R "rm /grub2/linux.cfg" "$1/boot.img" 2>/dev/null
	debugfs -w -R "write $1/linux.cfg /grub2/linux.cfg" "$1/boot.img" >/dev/null 2>&1
}
state_grub() {
	debugfs -R "cat /grub2/grubenv" "$1/boot.img" 2>/dev/null | grep -aE '^tscsync_(enable|pending)' | tr '\n' ' '
}

# --- run ---------------------------------------------------------------------
vm() {	# $1 = directory; one power-on
	cp /usr/share/edk2/ovmf/OVMF_VARS.fd "$1/vars.fd"
	timeout 120 qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 4 -m 1024 \
		-drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/ovmf/OVMF_CODE.fd \
		-drive if=pflash,format=raw,file="$1/vars.fd" \
		-drive format=raw,file="$1/esp.img" -drive format=raw,file="$1/swap.img" \
		-drive format=raw,file="$1/boot.img" \
		-nographic -no-reboot -monitor none -serial stdio </dev/null 2>&1 |
		tr -d '\r' | sed -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' >>"$1/log" || echo "VM timed out" >>"$1/log"
}

scenario() {	# $1 = driver|grub, $2 = mode, $3 = on|off: expected at the end
	local d=$T/$1-$2 i got=on
	mkdir "$d"
	"make_$1" "$d" "$2"
	for i in $(seq 0 "$CYCLES"); do
		echo "--- power-on $i" >>"$d/log"
		vm "$d"
		echo "guard after power-on $i: $("state_$1" "$d")" | tee -a "$d/log" >>"$d/summary"
	done
	# A normal boot: does tscsync still run?
	"set_cmdline_$1" "$d" "$2" 0
	echo "--- final boot" >>"$d/log"
	vm "$d"
	echo "guard after the final boot: $("state_$1" "$d")" >>"$d/summary"
	grep -aqE 'disabling tscsync' "$d/log" && got=off
	if [ "$(grep -ac 'GUEST: resumed' "$d/log")" != "$CYCLES" ] ||
		[ "$(grep -ac 'GUEST: fresh boot' "$d/log")" != 2 ]; then
		got="unknown (the guest did not resume $CYCLES times)"
	fi
	grep -aE 'GUEST:|tscsync-hibernate:|disabling' "$d/log" >>"$d/summary" || true
	if [ "$got" = "$3" ]; then echo PASS; else echo "FAIL"; tail -n 60 "$d/log" >>"$d/summary"; fi >"$d/result"
	echo "expected tscsync $3, got $got" >>"$d/result"
}

run=("driver none off" "driver fixed on" "grub none off" "grub fixed on" "driver busy off")
[ $# -gt 0 ] && run=("$*")
for s in "${run[@]}"; do
	# shellcheck disable=SC2086
	scenario $s &
done
wait

fail=0
for s in "${run[@]}"; do
	read -r a b _ <<<"$s"
	echo "================ $a, $b: $(tr '\n' ' ' <"$T/$a-$b/result" 2>/dev/null || echo "FAIL (setup)")"
	cat "$T/$a-$b/summary" 2>/dev/null || true
	grep -q '^PASS' "$T/$a-$b/result" 2>/dev/null || fail=1
done
exit $fail
