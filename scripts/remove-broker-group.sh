#!/bin/bash
set -euo pipefail

BROKER_NAME="${1:?Usage: $0 <broker-name>}"

POOL="$HOME/rocketmq-vms"
TMPD="$HOME/dev/rocketmq/.tmp"

echo "============================================"
echo "  Removing Broker Group: ${BROKER_NAME}"
echo "============================================"
echo ""

# Find matching VMs
VMS=$(virsh list --all 2>/dev/null | grep "rmq-${BROKER_NAME}" | awk '{print $2}' || true)

if [ -z "$VMS" ]; then
    echo "No VMs found matching 'rmq-${BROKER_NAME}'"
    exit 1
fi

echo "Found VMs:"
echo "$VMS"
echo ""

# Stop and undefine each VM
for VM in $VMS; do
    echo "Processing ${VM}..."

    # Stop if running
    if virsh domstate "$VM" 2>/dev/null | grep -q "running"; then
        echo "  Stopping ${VM}..."
        virsh destroy "$VM" 2>/dev/null || true
        sleep 2
    fi

    # Undefine (remove persistent config)
    echo "  Undefining ${VM}..."
    virsh undefine "$VM" 2>/dev/null || true

    # Delete disk image
    DISK="$POOL/${VM}.qcow2"
    if [ -f "$DISK" ]; then
        echo "  Deleting disk: ${DISK}"
        rm -f "$DISK"
    fi

    # Delete seed ISO
    ISO="$POOL/${VM}-seed.iso"
    if [ -f "$ISO" ]; then
        echo "  Deleting seed ISO: ${ISO}"
        rm -f "$ISO"
    fi

    echo "  [OK] ${VM} removed"
done

# Clean up temp files
rm -rf "$TMPD/iso-rmq-${BROKER_NAME}"*

echo ""
echo "Broker group '${BROKER_NAME}' removed from libvirt."
echo ""
echo "Note: The broker will auto-deregister from NameServer"
echo "after heartbeat timeout (~30s). To verify:"
echo "  ssh root@192.168.122.10 'cd /opt/rocketmq && sh bin/mqadmin clusterList -n 192.168.122.10:9876'"
