#!/bin/bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
if [ -d "$HOME/goinfre" ] && [ -w "$HOME/goinfre" ]; then
	STATE=$HOME/goinfre/.vm
else STATE=$REPO/.vm; fi
KEY=$STATE/id_ed25519
MOUNT=/lgtm
UBUNTU=resolute
GUEST=$(id -un)

saved() { cat "$STATE/$1" 2>/dev/null || echo "$2"; }
die() {
	echo "$*" >&2
	exit 1
}

usb_drive() {
	local d
	for d in /Volumes/* "/media/$GUEST"/* "/run/media/$GUEST"/*; do
		[ -d "$d" ] && [ -w "$d" ] || continue
		if [ "$(uname -s)" = Darwin ]; then
			diskutil info "$d" 2>/dev/null | grep -q 'Protocol: *USB' || continue
			! diskutil info "$d" | grep -q 'Personality: *MS-DOS' || continue
		else
			lsblk -nso TRAN "$(findmnt -no SOURCE "$d")" 2>/dev/null | grep -qx usb || continue
			[[ $(findmnt -no FSTYPE "$d") != @(vfat|msdos) ]] || continue
		fi
		echo "$d"
		return
	done
	return 1
}

if [ -z "${VM_DIR:-}" ] && [ ! -f "$STATE/data_dir" ] && DRIVE=$(usb_drive); then
	VM_DIR=$DRIVE/lgtm-vm
fi
if [ -n "${VM_DIR:-}" ]; then
	mkdir -p "$STATE" "$VM_DIR"
	(cd "$VM_DIR" && pwd) >"$STATE/data_dir"
fi
DATA=$(saved data_dir "$STATE")
PORT=${VM_SSH_PORT:-$(saved ssh_port 2222)}
CPUS=${VM_CPUS:-4}
MEMORY=${VM_MEMORY:-8192}
SIZE=${VM_DISK:-40G}
SWARM=4001

if [ "$(uname -m)" = x86_64 ]; then
	ARCH=amd64 GPU=virtio-vga QEMU="qemu-system-x86_64 -machine q35 -vga none"
else
	ARCH=arm64 GPU=virtio-gpu-pci QEMU="qemu-system-aarch64 -machine virt -bios edk2-aarch64-code.fd"
fi
if [ "$(uname -s)" = Darwin ]; then
	ACCEL=hvf QEMU="$QEMU -display cocoa,full-screen=on"
else
	QEMU="$QEMU -display gtk,full-screen=on"
	if [ -w /dev/kvm ]; then ACCEL=kvm; else ACCEL=tcg; fi
	HOST_RES=$(xrandr --current 2>/dev/null | awk '/ connected/ && match($0, /[0-9]+x[0-9]+\+/) {
		r = substr($0, RSTART, RLENGTH - 1); if (/ primary /) p = r; else if (!f) f = r
	} END { print p ? p : f }' || true)
fi
SCALE=${VM_SCALE:-$(saved scale $([ $ACCEL = hvf ] && echo 2 || echo 1))}
RES=${VM_RES:-${HOST_RES:-}}
[[ $RES =~ ^[0-9]+x[0-9]+$ ]] || RES=$((1280 * SCALE))x$((800 * SCALE))
IMG=$DATA/$UBUNTU-server-cloudimg-$ARCH.img
DISK=$DATA/lgtm-$ARCH.qcow2

guest() {
	ssh -p "$PORT" -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
		-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$GUEST@127.0.0.1" "$@"
}

running() { [[ $(ps -p "$(cat "$STATE/pid" 2>/dev/null)" -o command= 2>/dev/null) == *qemu-system* ]]; }

create() {
	if mount | grep -qE "^$(df -P "$DATA" | awk 'NR==2 {print $1}') on .*(vfat|msdos)"; then
		die "$DATA is FAT32, which cannot hold files over 4 GB; use exFAT or ext4"
	fi
	if [ ! -f "$IMG" ]; then
		echo "downloading $IMG"
		curl -fL --progress-bar -o "$IMG.part" \
			"https://cloud-images.ubuntu.com/$UBUNTU/current/$UBUNTU-server-cloudimg-$ARCH.img"
		mv "$IMG.part" "$IMG"
	fi
	printf 'instance-id: lgtm\nlocal-hostname: lgtm\n' >"$STATE/seed/meta-data"
	{
		echo '#cloud-config'
		cat <<EOF
users:
  - name: $GUEST
    uid: $(id -u)
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: false
    plain_text_passwd: lgtm
    ssh_authorized_keys: ["$(cat "$KEY.pub")"]
mounts:
  - [repo, $MOUNT, 9p, "trans=virtio,version=9p2000.L,msize=131072,cache=mmap,nofail", "0", "0"]
packages: [xfce4, xfce4-terminal, xserver-xorg, lightdm, firefox, make]
write_files:
  - path: /etc/lightdm/lightdm.conf.d/autologin.conf
    content: "[Seat:*]\nautologin-user=$GUEST\nuser-session=xfce\n"
runcmd:
  - sed -i '/WindowScalingFactor/s/value="1"/value="$SCALE"/' /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml
  - systemctl restart lightdm
EOF
	} >"$STATE/seed/user-data"
	echo "$SCALE" >"$STATE/scale"
	echo "creating $SIZE disk at $DISK"
	cp "$IMG" "$DISK.tmp"
	qemu-img resize -q -f qcow2 "$DISK.tmp" "$SIZE"
	mv "$DISK.tmp" "$DISK"
}

boot() {
	mkdir -p "$STATE/seed"
	[ -d "$DATA" ] || die "$DATA not found (is the drive plugged in?)"
	if [ "$DATA" != "$STATE" ] && [ -f "$DATA/id_ed25519" ]; then
		cp "$DATA/id_ed25519" "$DATA/id_ed25519.pub" "$STATE/"
		cp "$DATA"/seed/* "$STATE/seed/"
		chmod 600 "$KEY"
	fi
	[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -C lgtm-vm -f "$KEY"
	[ -f "$DISK" ] || create
	if [ "$DATA" != "$STATE" ] && [ ! -f "$DATA/id_ed25519" ]; then
		mkdir -p "$DATA/seed"
		cp "$STATE"/seed/* "$DATA/seed/"
		cp "$KEY" "$KEY.pub" "$DATA/"
	fi
	if running; then
		echo "VM is already running"
		return
	fi
	rm -f "$DATA/clean"
	[ $ACCEL != tcg ] || echo "warning: no access to /dev/kvm, the VM will be very slow"
	echo "$PORT" >"$STATE/ssh_port"
	echo "starting the VM ($CPUS CPUs, $MEMORY MiB, $RES, $ACCEL)"
	ulimit -n 65536 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
	set -m
	nohup $QEMU -accel $ACCEL -cpu max -smp "$CPUS" -m "$MEMORY" \
		-drive "if=virtio,format=qcow2,file=$DISK" \
		-drive "if=virtio,format=raw,readonly=on,file.driver=vvfat,file.dir=$STATE/seed,file.label=cidata" \
		-nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$PORT-:22,hostfwd=tcp::$SWARM-:$SWARM,hostfwd=udp::$SWARM-:$SWARM" \
		-virtfs "local,path=$REPO,mount_tag=repo,security_model=none" \
		-device "$GPU,xres=${RES%x*},yres=${RES#*x}" \
		-device virtio-rng-pci -device qemu-xhci -device usb-kbd -device usb-tablet \
		-serial "file:$STATE/boot.log" >"$STATE/qemu.log" 2>&1 &
	echo $! >"$STATE/pid"
	echo "waiting for the VM (several minutes on first boot, while the desktop installs)"
	sleep 1
	local n=0
	until guest true 2>/dev/null; do
		n=$((n + 1))
		if ! running || [ $n -ge 150 ]; then
			cat "$STATE/qemu.log"
			die "the VM did not come up, see $STATE/boot.log"
		fi
		sleep 2
	done
	guest "cloud-init status --wait" >/dev/null || [ $? -ne 255 ] ||
		die "the VM stopped during startup, see $STATE/boot.log"
	guest "mountpoint -q $MOUNT" || echo "warning: this repo is not mounted at $MOUNT in the VM"
	echo "VM is up, open a shell with: make vm-ssh"
}

confirm() {
	local answer
	read -rp "$1 [y/N] " answer || exit 1
	[ "$answer" = y ] || exit 1
}

teardown() {
	echo "deleting the cluster and the tunnel"
	guest -t "cd $MOUNT && make clean"
}

vm_start() {
	boot
	guest -t "cd $MOUNT && make"
}

vm_ssh() {
	running || die "the VM is not running, start it with: make vm"
	if [ -n "${CMD:-}" ]; then
		guest "cd $MOUNT; $CMD"
	else guest -t "cd $MOUNT; exec \$SHELL -l" || true; fi
}

vm_stop() {
	local clean=
	if ! running; then
		echo "VM is not running"
		return
	fi
	if teardown; then clean=1; else confirm "Not everything was deleted, an AWS server may still cost money. Stop the VM anyway?"; fi
	guest "sudo poweroff" >/dev/null 2>&1 || true
	local n=0
	while running && [ $n -lt 60 ]; do
		sleep 1
		n=$((n + 1))
	done
	! running || kill "$(cat "$STATE/pid")"
	rm -f "$STATE/pid"
	[ -z "$clean" ] || touch "$DATA/clean"
	echo "VM stopped"
}

vm_status() {
	if running; then
		echo "running (SSH on 127.0.0.1:$PORT, disk at $DISK)"
	elif [ -f "$DISK" ]; then
		echo "stopped (disk at $DISK)"
	else echo "not created"; fi
}

vm_destroy() {
	confirm "Delete the cluster, the tunnel, the VM and its disk at $DISK?"
	if [ -f "$DISK" ] && [ ! -f "$DATA/clean" ]; then
		(boot && teardown) ||
			confirm "Not everything was deleted, an AWS server may still cost money. Delete the VM anyway?"
	fi
	! running || kill "$(cat "$STATE/pid")"
	rm -f "$DISK" "$DISK.tmp" "$DATA/clean"
	echo "VM deleted, the downloaded image is kept in $DATA"
}

vm_help() {
	cat <<EOF
make              inside the VM: install Docker, k3d and kubectl, create the cluster, build the backend and frontend images, deploy k8s/,
                  then set up the tunnel
make clean        inside the VM: delete the cluster and the tunnel
make status       inside the VM: show the cluster, its nodes, pods, services and hostnames
make urls         inside the VM: show the links to the playground, the Grafana dashboards, logs, traces and metrics
make run          inside the VM: send a Go program to the API, print its reply and its IPFS links; FILE=main.go sends your own
make test         inside the VM: run the backend's tests
make tunnel       inside the VM: create a small AWS server that gives the IPFS node a public address
make tunnel-status  inside the VM: show the tunnel and whether the IPFS node is public
make tunnel-down  inside the VM: delete the AWS server and the tunnel, keeping the cluster
make vm           create the VM on first run, start it and open its window, then run make in it
make vm-ssh       open a shell in the VM, or run one command: make vm-ssh CMD="ls"
make vm-stop      delete the cluster and the tunnel, then shut the VM down, keeping its disk
make vm-status    show whether the VM is running
make vm-destroy   delete the cluster, the tunnel and the VM's disk

The VM logs in as $GUEST (password lgtm) and has this repo at $MOUNT.
Port $SWARM of this computer (TCP and UDP) goes to the IPFS node in the VM, so other IPFS peers can reach it.
It opens full screen at the screen's resolution; Cmd+F (macOS) or Ctrl+Alt+F (Linux)
leaves full screen, Ctrl+Alt+G releases the mouse and keyboard on Linux.
Settings: VM_DIR=<folder for the image and disk, e.g. a thumbdrive, not FAT32>
          VM_SSH_PORT=2222  VM_SCALE=1 or 2, for HiDPI screens (2 on macOS)
          VM_CPUS=4  VM_MEMORY=8192  VM_DISK=40G
          VM_RES=1920x1080 to override the detected screen resolution
          VM_DIR, VM_SSH_PORT and VM_SCALE are remembered.
With VM_DIR never set, a plugged-in USB drive is used (folder lgtm-vm) and remembered;
VM_DIR=$STATE goes back to this computer's disk.
VM files are kept in $STATE.
EOF
}

[ "$(type -t "vm_${1:-}")" = function ] || set -- help
"vm_$1"
