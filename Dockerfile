# syntax=docker/dockerfile:1
FROM debian:trixie-slim

ENV VM_THREADS=4 VM_MEMORY=4G VM_DISK=100G

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates cpio curl nftables openssh-client \
      qemu-system-x86 qemu-utils socat xorriso \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin qemu

# Debian installer. "current" moves on with each release, so fall back to the archive.
ARG DEBIAN_VERSION=13.8.0
ARG DEBIAN_SHA256=3770c7a54890f7574a68a8b402e553806a81d6bccfb379554caad3a9a857931e
RUN set -eu; mkdir -p /opt/debian; cd /opt/debian; \
    iso="debian-${DEBIAN_VERSION}-amd64-netinst.iso"; \
    curl -fL -o netinst.iso "https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/$iso" \
      || curl -fL -o netinst.iso "https://cdimage.debian.org/cdimage/archive/${DEBIAN_VERSION}/amd64/iso-cd/$iso"; \
    echo "$DEBIAN_SHA256  netinst.iso" | sha256sum -c -; \
    xorriso -osirrox on -indev netinst.iso \
      -extract /install.amd/vmlinuz vmlinuz -extract /install.amd/initrd.gz initrd.gz; \
    chmod 644 netinst.iso vmlinuz initrd.gz

# Answers for the unattended Debian installation
COPY <<'EOF' /opt/debian/preseed.cfg
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us
d-i netcfg/choose_interface select auto
d-i netcfg/get_hostname string gitlab-runner-vm
d-i netcfg/get_domain string
d-i hw-detect/load_firmware boolean false
d-i mirror/country string manual
d-i mirror/http/hostname string deb.debian.org
d-i mirror/http/directory string /debian
d-i mirror/http/proxy string
d-i passwd/root-login boolean true
d-i passwd/root-password-crypted password !!
d-i passwd/make-user boolean false
d-i clock-setup/utc boolean true
d-i clock-setup/ntp boolean true
d-i time/zone string Etc/UTC
d-i partman-auto/disk string /dev/vda
d-i partman-auto/method string regular
d-i partman-auto/choose_recipe select atomic
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i apt-setup/cdrom/set-first boolean false
d-i apt-setup/disable-cdrom-entries boolean true
tasksel tasksel/first multiselect
d-i pkgsel/include string openssh-server docker.io docker-cli docker-compose dbus ca-certificates unattended-upgrades
d-i pkgsel/upgrade select full-upgrade
d-i pkgsel/update-policy select unattended-upgrades
popularity-contest popularity-contest/participate boolean false
d-i grub-installer/only_debian boolean true
d-i grub-installer/bootdev string /dev/vda
d-i preseed/late_command string mkdir -p /target/root/.ssh; cp /authorized_keys /target/root/.ssh/authorized_keys; chmod 700 /target/root/.ssh; chmod 600 /target/root/.ssh/authorized_keys; in-target systemctl enable docker ssh fstrim.timer
d-i finish-install/reboot_in_progress note
d-i debian-installer/exit/poweroff boolean true
EOF

# "vm [command]": run a command in the VM, or open a shell
COPY --chmod=755 <<'EOF' /usr/local/bin/vm
#!/bin/bash
tty=(); [[ -t 0 && -t 1 ]] && tty=(-t)
exec ssh "${tty[@]}" -q -p 2222 -i /vm/ssh/id_ed25519 -o BatchMode=yes -o ConnectTimeout=5 \
  -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/vm/ssh/known_hosts root@127.0.0.1 "$@"
EOF

# "sync-runner": copy ./runner into the VM and start it
COPY --chmod=755 <<'EOF' /usr/local/bin/sync-runner
#!/bin/bash
set -euo pipefail
tar -C /runner -cf - . | vm 'mkdir -p /opt/gitlab-runner && tar --no-same-owner -xf - -C /opt/gitlab-runner'
vm 'cd /opt/gitlab-runner && docker compose up -d --remove-orphans' </dev/null
EOF

COPY --chmod=755 <<'EOF' /usr/local/bin/entrypoint
#!/bin/bash
set -euo pipefail

log() { echo "[runner-vm] $*"; }
die() { log "ERROR: $*"; exit 1; }

[[ -c /dev/kvm ]] || die "/dev/kvm is missing. Is AMD-V (SVM) enabled in the BIOS?"
[[ -f /runner/docker-compose.yml || -f /runner/compose.yml ]] || die "no compose file in ./runner"
[[ -f /runner/config/config.toml ]] || die "runner/config/config.toml is missing, copy config.toml.example"

DISK=/vm/disk.qcow2
PARTIAL=/vm/disk.installing.qcow2
MONITOR=/run/vm/monitor.sock
install -d -o qemu -g qemu -m 700 /run/vm
stopping=0 installing=0 qemu_pid=

# --- Firewall: the VM may use the internet, but no private networks -----------
# Rules match the qemu user in this container, so root in the VM can't change them.
setup_firewall() {
  local url hostport host port ips ip allow=
  while read -r url; do
    [[ $url == http://* ]] && port=80 || port=443
    hostport=${url#*://}; hostport=${hostport%%/*}; host=${hostport%%:*}
    [[ $hostport == *:* ]] && port=${hostport##*:}
    ips=
    for _ in {1..10}; do
      ips=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u) && [[ $ips ]] && break
      sleep 3
    done
    [[ $ips ]] || log "WARNING: cannot resolve $host"
    for ip in $ips; do
      log "firewall: allowing GitLab at $ip:$port"
      allow+="meta skuid qemu ip daddr $ip tcp dport $port accept"$'\n'
    done
  done < <(sed -nE 's/^[[:space:]]*url[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' /runner/config/config.toml)

  nft -f - <<NFT
table inet runner_vm
delete table inet runner_vm
table inet runner_vm {
  chain output {
    type filter hook output priority 0; policy accept;
    oifname "lo" accept
    $allow
    meta skuid qemu meta nfproto ipv6 drop
    meta skuid qemu ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } drop
  }
}
NFT
}

# --- QEMU, running as an unprivileged user without capabilities ---------------
start_qemu() {
  local disk=$1; shift
  rm -f "$MONITOR"
  setpriv --reuid=qemu --regid=qemu --groups="$(stat -c %g /dev/kvm)" --inh-caps=-all --no-new-privs \
    qemu-system-x86_64 -name gitlab-runner-vm -nodefaults -display none \
      -machine q35,accel=kvm -cpu host,svm=off,vmx=off -smp "$VM_THREADS" -m "$VM_MEMORY" \
      -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny \
      -drive "file=$disk,if=none,id=disk0,format=qcow2,discard=unmap,detect-zeroes=unmap" \
      -device virtio-blk-pci,drive=disk0,addr=0x4 \
      -netdev user,id=net0,ipv6=off,hostfwd=tcp:127.0.0.1:2222-:22 \
      -device virtio-net-pci,netdev=net0,addr=0x5 \
      -device virtio-rng-pci,addr=0x6 \
      -chardev stdio,id=console,signal=off -serial chardev:console \
      -monitor "unix:$MONITOR,server=on,wait=off" "$@" &
  qemu_pid=$!
}

wait_qemu() {
  local rc
  while :; do
    rc=0; wait "$qemu_pid" || rc=$?
    # A trapped signal also ends "wait", so only stop once qemu is gone.
    [[ $rc -gt 128 && -d /proc/$qemu_pid ]] || return "$rc"
  done
}

monitor() { echo "$1" | socat - "UNIX-CONNECT:$MONITOR" >/dev/null 2>&1 || true; }

shutdown_vm() {
  stopping=1
  [[ $qemu_pid ]] || exit 0
  if ((installing)); then log "stopping the installation"; monitor quit
  else log "shutting down the VM"; monitor system_powerdown; fi
}
trap shutdown_vm TERM INT

# --- First start: install Debian ----------------------------------------------
install_debian() {
  log "installing Debian, this takes a few minutes"
  installing=1
  rm -f "$DISK" "$PARTIAL" /vm/ssh/known_hosts
  qemu-img create -q -f qcow2 "$PARTIAL" "$VM_DISK"
  chmod 600 "$PARTIAL"
  chown qemu:qemu "$PARTIAL"

  local extra; extra=$(mktemp -d)
  cp /opt/debian/preseed.cfg "$extra/"
  cp /vm/ssh/id_ed25519.pub "$extra/authorized_keys"
  { cat /opt/debian/initrd.gz
    (cd "$extra" && printf '%s\n' preseed.cfg authorized_keys | cpio -o -H newc -R 0:0 --quiet | gzip)
  } > /run/vm/initrd.gz
  chmod 644 /run/vm/initrd.gz

  start_qemu "$PARTIAL" -no-reboot \
    -kernel /opt/debian/vmlinuz -initrd /run/vm/initrd.gz \
    -append "auto=true priority=critical DEBIAN_FRONTEND=text console=ttyS0 --- console=ttyS0" \
    -drive file=/opt/debian/netinst.iso,if=none,id=cd0,media=cdrom,readonly=on \
    -device ide-cd,drive=cd0,bus=ide.0
  wait_qemu || die "installation failed"
  ((stopping)) && exit 0
  rm -rf "$extra" /run/vm/initrd.gz
  mv "$PARTIAL" "$DISK"
  installing=0
  log "Debian is installed"
}

# --- Every start: copy ./runner into the VM and start it ----------------------
provision() {
  for _ in {1..60}; do
    if vm true </dev/null 2>/dev/null; then
      log "copying ./runner into the VM and starting it"
      if sync-runner; then log "READY: the runner is running in the VM"; return; fi
      log "starting the runner failed, trying again"
    fi
    sleep 5
  done
  log "ERROR: could not start the runner in the VM"
}

if [[ ! -f /vm/ssh/id_ed25519 ]]; then
  install -d -m 700 /vm/ssh
  ssh-keygen -q -t ed25519 -N '' -C runner-vm -f /vm/ssh/id_ed25519
  rm -f "$DISK"   # a disk without its key would be unreachable
fi

setup_firewall
[[ -f $DISK ]] || install_debian

log "starting the VM: $VM_THREADS threads, $VM_MEMORY memory"
start_qemu "$DISK"
provision &
wait_qemu
EOF

ENTRYPOINT ["entrypoint"]
