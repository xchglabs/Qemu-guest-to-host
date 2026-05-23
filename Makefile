# qemu-edu-escape — boot an Ubuntu guest with -device edu, deploy poc.c, run it.
#
# Typical workflow (multiple terminals):
#   term 1:  make run             # boot the VM, leave it running
#   term 2:  nc -nvlp 4444        # listener for the reverse shell
#   term 3:  make exploit         # scp poc.c, gcc on the guest
#            make ssh             # log in, then `sudo ./pwn`
#
# Targets:
#   make run         - boot the VM with -device edu (foreground; Ctrl-A x to quit)
#   make ssh         - interactive shell into the running VM
#   make wait-ssh    - blocks until sshd inside the guest answers
#   make deploy      - scp poc.c into the guest
#   make exploit     - deploy + compile (~/pwn ready inside the guest)
#   make run-exploit - deploy + compile + run `sudo ./pwn` over SSH
#   make gdb         - attach gdb to the running QEMU host process
#   make check-edu   - verify your QEMU build actually ships -device edu
#   make clean       - remove seed.iso + cloud-init/
#   make distclean   - also remove qcow2 + ssh key

# ----- knobs --------------------------------------------------------------
# Override on the command line:  make QEMU=/path/to/qemu-system-x86_64 run
QEMU       ?= qemu-system-x86_64
SSH_PORT   ?= 2222
LPORT      ?= 4444
MEM        ?= 2G
SMP        ?= 2

UBUNTU_URL := https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img
IMAGE      := ubuntu.qcow2
SEED       := seed.iso
SSH_KEY    := id_pwn
GUEST      := ubuntu@localhost

SSH_COMMON := -i $(SSH_KEY) \
              -o StrictHostKeyChecking=no \
              -o UserKnownHostsFile=/dev/null \
              -o LogLevel=ERROR
SSH_OPTS   := $(SSH_COMMON) -p $(SSH_PORT)
SCP_OPTS   := $(SSH_COMMON) -P $(SSH_PORT)

# ----- one-time setup -----------------------------------------------------
$(IMAGE):
	@echo "==> Downloading Ubuntu 24.04 cloud image (~700MB, one time)"
	wget -O $@.dl $(UBUNTU_URL)
	mv $@.dl $@
	qemu-img resize $@ 10G

$(SSH_KEY):
	ssh-keygen -t ed25519 -N '' -f $@ -C qemu-edu-escape

cloud-init/user-data: $(SSH_KEY)
	@mkdir -p cloud-init
	@{ \
	  echo "#cloud-config"; \
	  echo "ssh_pwauth: false"; \
	  echo "users:"; \
	  echo "  - name: ubuntu"; \
	  echo "    sudo: ALL=(ALL) NOPASSWD:ALL"; \
	  echo "    shell: /bin/bash"; \
	  echo "    ssh_authorized_keys:"; \
	  echo "      - $$(cat $(SSH_KEY).pub)"; \
	  echo "package_update: true"; \
	  echo "packages:"; \
	  echo "  - gcc"; \
	  echo "  - make"; \
	  echo "  - pciutils"; \
	} > $@

cloud-init/meta-data:
	@mkdir -p cloud-init
	@{ echo "instance-id: pwn-vm"; echo "local-hostname: pwn-vm"; } > $@

$(SEED): cloud-init/user-data cloud-init/meta-data
	genisoimage -quiet -output $@ -volid cidata -joliet -rock \
	    cloud-init/user-data cloud-init/meta-data

image: $(IMAGE)
seed:  $(SEED)

# ----- launch -------------------------------------------------------------
# -device edu       : the vulnerable PCI test device (needs CONFIG_TEST_DEVICES=y)
# -netdev user      : NAT'd networking with SSH forward host:$(SSH_PORT) -> guest:22
# -serial file:...  : guest serial output to file (don't fight QEMU monitor for stdio)
QEMU_FLAGS := \
	-m $(MEM) -enable-kvm -cpu host -smp $(SMP) \
	-drive file=$(IMAGE),if=virtio,format=qcow2 \
	-drive file=$(SEED),if=virtio,format=raw,readonly=on \
	-netdev user,id=n0,hostfwd=tcp::$(SSH_PORT)-:22 \
	-device virtio-net-pci,netdev=n0 \
	-device edu \
	-display none -serial file:guest-serial.log -monitor stdio

run: check-edu $(IMAGE) $(SEED)
	@echo "==> Booting VM. First boot does apt installs (~1-2 min before ssh works)."
	@echo "==> SSH from another terminal:   make ssh"
	@echo "==> Listener in another terminal: nc -nvlp $(LPORT)"
	@echo "==> Quit QEMU:                   type 'quit' at the (qemu) prompt"
	$(QEMU) $(QEMU_FLAGS)

# ----- guest interaction --------------------------------------------------
ssh: $(SSH_KEY)
	ssh $(SSH_OPTS) $(GUEST)

wait-ssh: $(SSH_KEY)
	@until ssh $(SSH_OPTS) -o ConnectTimeout=2 $(GUEST) true 2>/dev/null; do \
	    echo "waiting for sshd (cloud-init may still be running)..."; sleep 3; \
	done
	@echo "guest ssh is up"

deploy: poc.c wait-ssh
	scp $(SCP_OPTS) poc.c $(GUEST):poc.c

exploit: deploy
	ssh $(SSH_OPTS) $(GUEST) 'gcc -O2 -Wall -o pwn poc.c'
	@echo "==> built ~/pwn on guest. ssh in and run: sudo ./pwn"

run-exploit: exploit
	ssh $(SSH_OPTS) -t $(GUEST) 'sudo ./pwn'

# Attach gdb to the running QEMU process for host-side device debugging.
gdb:
	@PID=$$(pgrep -f '$(QEMU).*edu' | head -n1); \
	if [ -z "$$PID" ]; then \
	    echo "No running QEMU found. Start it with: make run"; exit 1; \
	fi; \
	echo "Attaching to QEMU pid $$PID"; \
	gdb -q $$(which $(QEMU) 2>/dev/null || echo $(QEMU)) -p $$PID \
	    -ex 'set pagination off' \
	    -ex 'break edu_dma_timer' \
	    -ex 'break edu_mmio_write'

# ----- sanity -------------------------------------------------------------
# Confirm `-device edu` actually exists in the QEMU build the user pointed at.
# If it doesn't, the build was made without CONFIG_TEST_DEVICES — they need
# to rebuild QEMU, or use the Dockerfile in this directory.
check-edu:
	@if ! command -v $(QEMU) >/dev/null 2>&1 && [ ! -x $(QEMU) ]; then \
	    echo "ERROR: $(QEMU) not found. Install QEMU or set QEMU=/path/to/qemu-system-x86_64"; \
	    exit 1; \
	fi
	@if ! $(QEMU) -device help 2>&1 | grep -q 'name "edu"'; then \
	    echo "ERROR: $(QEMU) was built without -device edu (CONFIG_TEST_DEVICES=n)."; \
	    echo "       Distro QEMUs strip this out. Build from source with"; \
	    echo "       'configure --target-list=x86_64-softmmu' (defaults include EDU),"; \
	    echo "       or use the Dockerfile next to this Makefile."; \
	    exit 1; \
	fi
	@echo "OK: $(QEMU) has -device edu"

# ----- housekeeping -------------------------------------------------------
clean:
	rm -f $(SEED) guest-serial.log
	rm -rf cloud-init

distclean: clean
	rm -f $(IMAGE) $(SSH_KEY) $(SSH_KEY).pub

.PHONY: image seed run ssh wait-ssh deploy exploit run-exploit gdb check-edu clean distclean
