#!/bin/bash
set -euo pipefail

POOL="$HOME/rocketmq-vms"
BASE_IMG="$POOL/ubuntu-cloud.qcow2"
BASE_TEMPLATE="$POOL/rocketmq-base.qcow2"
RMQ_SRC="/home/frost/dev/rocketmq/rocketmq-all-5.5.0-bin-release"
JDK_TAR="$HOME/dev/kafka/OpenJDK21U-jdk_x64_linux_hotspot_21.0.12_8.tar.gz"
DASH_JAR="$HOME/dev/rocketmq/rocketmq-dashboard-2.0.0.jar"
UBUNTU_URL="https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img"
VM_PASS="ubuntu"

mkdir -p "$POOL"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
TMPD="$PROJECT_DIR/.tmp"
mkdir -p "$TMPD"

echo "=== Step 1: Create libvirt storage pool ==="
virsh pool-define-as rocketmq dir - - - - "$POOL" 2>/dev/null || true
virsh pool-build rocketmq 2>/dev/null || true
virsh pool-start rocketmq 2>/dev/null || true
virsh pool-autostart rocketmq 2>/dev/null || true

echo "=== Step 2: Download Ubuntu cloud image ==="
if [ ! -f "$BASE_IMG" ]; then
    curl -L --noproxy '*' -o "$BASE_IMG" "$UBUNTU_URL"
fi
echo "Base image: $BASE_IMG"

echo "=== Step 3: Create overlay disk ==="
OVERLAY="$POOL/base-build.qcow2"
qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$OVERLAY" 30G

echo "=== Step 4: Customize image (user, password, SSH key) ==="
# Unset proxy to avoid DNS issues inside supermin appliance
sudo env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
    virt-customize -a "$OVERLAY" \
    --run-command "useradd -m -s /bin/bash ubuntu && echo 'ubuntu:${VM_PASS}' | chpasswd && echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ubuntu" \
    --password "root:password:root" \
    --ssh-inject "root:file:$HOME/.ssh/id_ed25519.pub" \
    --ssh-inject "ubuntu:file:$HOME/.ssh/id_ed25519.pub" \
    --run-command "sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config" \
    --run-command "systemctl enable ssh" 2>&1

echo "=== Step 5: Upload JDK, RocketMQ, Dashboard into image ==="
echo "Creating rocketmq tarball..."
tar czf "$TMPD/rocketmq.tar.gz" -C "$(dirname "$RMQ_SRC")" "$(basename "$RMQ_SRC")"

sudo env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
    virt-customize -a "$OVERLAY" \
    --upload "$JDK_TAR:/opt/jdk.tar.gz" \
    --upload "$TMPD/rocketmq.tar.gz:/opt/rocketmq.tar.gz" \
    --run-command "tar xzf /opt/jdk.tar.gz -C /opt/ && rm /opt/jdk.tar.gz && ln -sf /opt/jdk-21.0.12+8 /opt/jdk" \
    --run-command "tar xzf /opt/rocketmq.tar.gz -C /opt/ && rm /opt/rocketmq.tar.gz && ln -sf /opt/rocketmq-all-5.5.0-bin-release /opt/rocketmq && chmod +x /opt/rocketmq/bin/*" \
    --run-command "rm -rf /var/lib/cloud /etc/netplan/*.yaml /etc/ssh/sshd_config.d/*.conf" \
    --run-command "truncate -s 0 /etc/machine-id" 2>&1

echo "Uploading dashboard jar..."
sudo env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
    virt-customize -a "$OVERLAY" \
    --upload "$DASH_JAR:/opt/rocketmq/lib/rocketmq-dashboard.jar" 2>&1

rm -f "$TMPD/rocketmq.tar.gz"

echo "=== Step 6: Finalize base image ==="
mv "$OVERLAY" "$BASE_TEMPLATE"

echo ""
echo "=== Base image created successfully ==="
echo "Location: $BASE_TEMPLATE"
echo "VM user: ubuntu / password: $VM_PASS"
echo "SSH: use your host key (injected via virt-customize)"
ls -lh "$BASE_TEMPLATE"
echo ""
echo "Next step: bash scripts/01-launch-cluster.sh"
