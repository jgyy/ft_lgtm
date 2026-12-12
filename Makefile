SHELL := /bin/bash

VM_CPUS ?= 4
VM_MEMORY ?= 8192
VM_DISK ?= 40G
UBUNTU := resolute
STATE := $(CURDIR)/.vm
KEY := $(STATE)/id_ed25519
MOUNT := /lgtm
GUEST := $(shell id -un)
GUEST_UID := $(shell id -u)

ifdef VM_DIR
$(shell mkdir -p "$(STATE)" "$(VM_DIR)" && cd "$(VM_DIR)" && pwd >"$(STATE)/data_dir")
endif
DATA := $(shell cat "$(STATE)/data_dir" 2>/dev/null || echo "$(STATE)")
VM_SSH_PORT ?= $(shell cat "$(STATE)/ssh_port" 2>/dev/null || echo 2222)

ifeq ($(shell uname -m),x86_64)
ARCH := amd64
QEMU := qemu-system-x86_64 -machine q35 -vga none
GPU := virtio-vga
else
ARCH := arm64
QEMU := qemu-system-aarch64 -machine virt -bios edk2-aarch64-code.fd
GPU := virtio-gpu-pci
endif
ACCEL := $(shell [ "$$(uname -s)" = Darwin ] && echo hvf || { [ -w /dev/kvm ] && echo kvm || echo tcg; })
VM_SCALE ?= $(shell cat "$(STATE)/scale" 2>/dev/null || echo $(if $(filter hvf,$(ACCEL)),2,1))
IMG := $(DATA)/$(UBUNTU)-server-cloudimg-$(ARCH).img
DISK := $(DATA)/lgtm-$(ARCH).qcow2

SSH = ssh -p $(VM_SSH_PORT) -i "$(KEY)" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
	-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR $(GUEST)@127.0.0.1
RUNNING = ps -p "$$(cat "$(STATE)/pid" 2>/dev/null)" -o command= 2>/dev/null | grep -q qemu-system

define USER_DATA
users:
  - name: $(GUEST)
    uid: $(GUEST_UID)
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: false
    plain_text_passwd: lgtm
    ssh_authorized_keys: ["SSH_PUBLIC_KEY"]
mounts:
  - [repo, $(MOUNT), 9p, "trans=virtio,version=9p2000.L,msize=131072,cache=mmap,nofail", "0", "0"]
packages: [xfce4, xfce4-terminal, xserver-xorg, lightdm, firefox]
write_files:
  - path: /etc/lightdm/lightdm.conf.d/autologin.conf
    content: "[Seat:*]\nautologin-user=$(GUEST)\nuser-session=xfce\n"
runcmd:
  - sed -i '/WindowScalingFactor/s/value="1"/value="$(VM_SCALE)"/' /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml
  - systemctl restart lightdm
endef
export USER_DATA

.PHONY: help vm vm-ssh vm-stop vm-status vm-destroy

help:
	@echo "make vm           create the VM on first run, start it and open its window"
	@echo "make vm-ssh       open a shell in the VM, or run one command: make vm-ssh CMD=\"ls\""
	@echo "make vm-stop      shut the VM down, keeping its disk"
	@echo "make vm-status    show whether the VM is running"
	@echo "make vm-destroy   delete the VM's disk"
	@echo
	@echo "The VM logs in as $(GUEST) (password lgtm) and has this repo at $(MOUNT)."
	@echo "Settings: VM_DIR=<folder for the image and disk, e.g. a thumbdrive, not FAT32>"
	@echo "          VM_SSH_PORT=2222  VM_SCALE=1 or 2, screen size (2 on macOS)"
	@echo "          VM_CPUS=4  VM_MEMORY=8192  VM_DISK=40G"
	@echo "          VM_DIR, VM_SSH_PORT and VM_SCALE are remembered."

vm:
	@mkdir -p "$(STATE)/seed"
	@[ -d "$(DATA)" ] || { echo "$(DATA) not found (is the drive plugged in?)"; exit 1; }
	@[ -f "$(KEY)" ] || ssh-keygen -q -t ed25519 -N "" -C lgtm-vm -f "$(KEY)"
	@set -e; if [ ! -f "$(DISK)" ]; then \
	  if mount | grep -E "^$$(df -P "$(DATA)" | awk 'NR==2 {print $$1}') on .*(vfat|msdos)" >/dev/null; then \
	    echo "$(DATA) is FAT32, which cannot hold files over 4 GB; use exFAT or ext4"; exit 1; \
	  fi; \
	  if [ ! -f "$(IMG)" ]; then \
	    echo "downloading $(IMG)"; \
	    curl -fL --progress-bar -o "$(IMG).part" \
	      "https://cloud-images.ubuntu.com/$(UBUNTU)/current/$(UBUNTU)-server-cloudimg-$(ARCH).img"; \
	    mv "$(IMG).part" "$(IMG)"; \
	  fi; \
	  printf 'instance-id: lgtm\nlocal-hostname: lgtm\n' >"$(STATE)/seed/meta-data"; \
	  printf '#cloud-config\n%s\n' "$${USER_DATA/SSH_PUBLIC_KEY/$$(cat "$(KEY).pub")}" \
	    >"$(STATE)/seed/user-data"; \
	  echo "$(VM_SCALE)" >"$(STATE)/scale"; \
	  echo "creating $(VM_DISK) disk at $(DISK)"; \
	  cp "$(IMG)" "$(DISK).tmp"; \
	  qemu-img resize -q -f qcow2 "$(DISK).tmp" "$(VM_DISK)"; \
	  mv "$(DISK).tmp" "$(DISK)"; \
	fi
	@set -e; if $(RUNNING); then echo "VM is already running"; exit 0; fi; \
	[ $(ACCEL) != tcg ] || echo "warning: no access to /dev/kvm, the VM will be very slow"; \
	echo "$(VM_SSH_PORT)" >"$(STATE)/ssh_port"; \
	echo "starting the VM ($(VM_CPUS) CPUs, $(VM_MEMORY) MiB, $(ACCEL))"; \
	set -m; \
	nohup $(QEMU) -accel $(ACCEL) -cpu max -smp $(VM_CPUS) -m $(VM_MEMORY) \
	  -drive "if=virtio,format=qcow2,file=$(DISK)" \
	  -drive "if=virtio,format=raw,readonly=on,file.driver=vvfat,file.dir=$(STATE)/seed,file.label=cidata" \
	  -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$(VM_SSH_PORT)-:22" \
	  -virtfs "local,path=$(CURDIR),mount_tag=repo,security_model=none" \
	  -device "$(GPU),xres=$$((1280 * $(VM_SCALE))),yres=$$((800 * $(VM_SCALE)))" \
	  -device virtio-rng-pci -device qemu-xhci -device usb-kbd -device usb-tablet \
	  -serial "file:$(STATE)/boot.log" >"$(STATE)/qemu.log" 2>&1 & \
	echo $$! >"$(STATE)/pid"; \
	echo "waiting for the VM (several minutes on first boot, while the desktop installs)"; \
	sleep 1; n=0; \
	until $(SSH) true 2>/dev/null; do \
	  n=$$((n + 1)); \
	  if ! $(RUNNING) || [ $$n -ge 150 ]; then \
	    cat "$(STATE)/qemu.log"; echo "the VM did not come up, see $(STATE)/boot.log"; exit 1; \
	  fi; \
	  sleep 2; \
	done; \
	$(SSH) "cloud-init status --wait" >/dev/null || [ $$? -ne 255 ] || \
	  { echo "the VM stopped during startup, see $(STATE)/boot.log"; exit 1; }; \
	$(SSH) "mountpoint -q $(MOUNT)" || echo "warning: this repo is not mounted at $(MOUNT) in the VM"; \
	echo "VM is up, open a shell with: make vm-ssh"

vm-ssh:
	@$(RUNNING) || { echo "the VM is not running, start it with: make vm"; exit 1; }
ifdef CMD
	@$(SSH) 'cd $(MOUNT); $(CMD)'
else
	@$(SSH) -t 'cd $(MOUNT); exec $$SHELL -l' || true
endif

vm-stop:
	@if ! $(RUNNING); then echo "VM is not running"; exit 0; fi; \
	$(SSH) "sudo poweroff" >/dev/null 2>&1 || true; \
	n=0; while $(RUNNING) && [ $$n -lt 60 ]; do sleep 1; n=$$((n + 1)); done; \
	if $(RUNNING); then kill "$$(cat "$(STATE)/pid")"; fi; \
	rm -f "$(STATE)/pid"; echo "VM stopped"

vm-status:
	@if $(RUNNING); then echo "running (SSH on 127.0.0.1:$(VM_SSH_PORT), disk at $(DISK))"; \
	elif [ -f "$(DISK)" ]; then echo "stopped (disk at $(DISK))"; \
	else echo "not created"; fi

vm-destroy:
	@read -rp "Delete the VM and its disk at $(DISK)? [y/N] " answer; [ "$$answer" = y ]
	@if $(RUNNING); then kill "$$(cat "$(STATE)/pid")"; fi
	@rm -f "$(DISK)" "$(DISK).tmp"
	@echo "VM deleted, the downloaded image is kept in $(DATA)"
