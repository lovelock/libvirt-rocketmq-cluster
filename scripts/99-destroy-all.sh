#!/bin/bash
set -euo pipefail

POOL="$HOME/rocketmq-vms"

echo "============================================"
echo "  Destroying all RocketMQ VMs"
echo "============================================"
echo ""

# Get all rmq VMs
VMS=$(virsh list --all 2>/dev/null | grep rmq | awk '{print $2}' || true)

if [ -z "$VMS" ]; then
    echo "No RocketMQ VMs found."
else
    for vm in $VMS; do
        echo "Destroying: $vm"
        virsh destroy "$vm" 2>/dev/null || true
        virsh undefine "$vm" --remove-all-storage 2>/dev/null || true
        echo "[OK] $vm"
    done
fi

echo ""
echo "Cleaning up images..."
rm -f "$POOL"/rmq-*.qcow2 2>/dev/null || true
rm -f "$POOL"/rmq-*.iso 2>/dev/null || true

echo ""
echo "============================================"
echo "  All RocketMQ VMs destroyed!"
echo "============================================"
echo ""
echo "Remaining VMs:"
virsh list --all 2>/dev/null | grep -v "rmq" || echo "(none)"
echo ""
echo "Remaining images in pool:"
ls -lh "$POOL"/rmq-* 2>/dev/null || echo "(none)"
