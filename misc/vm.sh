#!/bin/bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
STATE=$REPO/.vm
KEY=$STATE/id_ed25519
MOUNT=/lgtm
UBUNTU=resolute
GUEST=$(id -un)

saved() { cat "$STATE/$1" 2>/dev/null || echo "$2"; }
die() { echo "$*" >&2; exit 1; }

if [ -n "${VM_DIR:-}" ]; then
  mkdir -p "$STATE" "$VM_DIR"
  (cd "$VM_DIR" && pwd) >"$STATE/data_dir"
fi
DATA=$(saved data_dir "$STATE")
PORT=${VM_SSH_PORT:-$(saved ssh_port 2222)}
CPUS=${VM_CPUS:-4}
MEMORY=${VM_MEMORY:-8192}
SIZE=${VM_DISK:-40G}

if [ "$(uname -m)" = x86_64 ]; then
  ARCH=amd64 GPU=virtio-vga QEMU="qemu-system-x86_64 -machine q35 -vga none"
else
  ARCH=arm64 GPU=virtio-gpu-pci QEMU="qemu-system-aarch64 -machine virt -bios edk2-aarch64-code.fd"
fi
if [ "$(uname -s)" = Darwin ]; then
  ACCEL=hvf QEMU="$QEMU -display cocoa,full-screen=on"
elif [ -w /dev/kvm ]; then ACCEL=kvm
else ACCEL=tcg; fi
SCALE=${VM_SCALE:-$(saved scale $([ $ACCEL = hvf ] && echo 2 || echo 1))}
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
  { echo '#cloud-config'; cat <<EOF; } >"$STATE/seed/user-data"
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
  echo "$SCALE" >"$STATE/scale"
  echo "creating $SIZE disk at $DISK"
  cp "$IMG" "$DISK.tmp"
  qemu-img resize -q -f qcow2 "$DISK.tmp" "$SIZE"
  mv "$DISK.tmp" "$DISK"
}

vm_start() {
  mkdir -p "$STATE/seed"
  [ -d "$DATA" ] || die "$DATA not found (is the drive plugged in?)"
  [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -C lgtm-vm -f "$KEY"
  [ -f "$DISK" ] || create
  if running; then echo "VM is already running"; return; fi
  [ $ACCEL != tcg ] || echo "warning: no access to /dev/kvm, the VM will be very slow"
  echo "$PORT" >"$STATE/ssh_port"
  echo "starting the VM ($CPUS CPUs, $MEMORY MiB, $ACCEL)"
  set -m
  nohup $QEMU -accel $ACCEL -cpu max -smp "$CPUS" -m "$MEMORY" \
    -drive "if=virtio,format=qcow2,file=$DISK" \
    -drive "if=virtio,format=raw,readonly=on,file.driver=vvfat,file.dir=$STATE/seed,file.label=cidata" \
    -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$PORT-:22" \
    -virtfs "local,path=$REPO,mount_tag=repo,security_model=none" \
    -device "$GPU,xres=$((1280 * SCALE)),yres=$((800 * SCALE))" \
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

vm_ssh() {
  running || die "the VM is not running, start it with: make vm"
  if [ -n "${CMD:-}" ]; then guest "cd $MOUNT; $CMD"
  else guest -t "cd $MOUNT; exec \$SHELL -l" || true; fi
}

vm_stop() {
  if ! running; then echo "VM is not running"; return; fi
  guest "sudo poweroff" >/dev/null 2>&1 || true
  local n=0
  while running && [ $n -lt 60 ]; do sleep 1; n=$((n + 1)); done
  ! running || kill "$(cat "$STATE/pid")"
  rm -f "$STATE/pid"
  echo "VM stopped"
}

vm_status() {
  if running; then echo "running (SSH on 127.0.0.1:$PORT, disk at $DISK)"
  elif [ -f "$DISK" ]; then echo "stopped (disk at $DISK)"
  else echo "not created"; fi
}

vm_destroy() {
  read -rp "Delete the VM and its disk at $DISK? [y/N] " answer
  [ "$answer" = y ] || exit 1
  ! running || kill "$(cat "$STATE/pid")"
  rm -f "$DISK" "$DISK.tmp"
  echo "VM deleted, the downloaded image is kept in $DATA"
}

vm_help() {
  cat <<EOF
make              inside the VM: install Docker, k3d and kubectl, create the cluster, deploy k8s/
make clean        inside the VM: delete the cluster
make status       inside the VM: show the cluster, its nodes, pods, services and hostnames
make vm           create the VM on first run, start it and open its window
make vm-ssh       open a shell in the VM, or run one command: make vm-ssh CMD="ls"
make vm-stop      shut the VM down, keeping its disk
make vm-status    show whether the VM is running
make vm-destroy   delete the VM's disk

The VM logs in as $GUEST (password lgtm) and has this repo at $MOUNT.
On macOS it opens full screen at the screen's resolution, Cmd+F leaves full screen.
Settings: VM_DIR=<folder for the image and disk, e.g. a thumbdrive, not FAT32>
          VM_SSH_PORT=2222  VM_SCALE=1 or 2, for HiDPI screens (2 on macOS)
          VM_CPUS=4  VM_MEMORY=8192  VM_DISK=40G
          VM_DIR, VM_SSH_PORT and VM_SCALE are remembered.
EOF
}

[ "$(type -t "vm_${1:-}")" = function ] || set -- help
"vm_$1"
