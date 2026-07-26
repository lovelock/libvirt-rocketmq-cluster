#!/bin/bash
set -euo pipefail

echo "============================================"
echo "  Shutdown All RocketMQ VMs"
echo "============================================"
echo ""

# Shutdown order: Proxy/Dashboard → Brokers → NameServers
# (reverse of startup order to avoid connection errors)

echo "--- Phase 1: Shutdown Proxy & Dashboard ---"
for NAME in rmq-proxy1 rmq-dash; do
    if virsh domstate "$NAME" 2>/dev/null | grep -q "running"; then
        echo "  Shutting down ${NAME}..."
        virsh shutdown "$NAME" 2>/dev/null || true
    else
        echo "  ${NAME} already stopped"
    fi
done

echo ""
echo "Waiting 5s for Proxy & Dashboard to stop..."
sleep 5

echo ""
echo "--- Phase 2: Shutdown Brokers ---"
for NAME in $(virsh list --all 2>/dev/null | grep rmq-broker | awk '{print $2}' | sort); do
    if virsh domstate "$NAME" 2>/dev/null | grep -q "running"; then
        echo "  Shutting down ${NAME}..."
        virsh shutdown "$NAME" 2>/dev/null || true
    else
        echo "  ${NAME} already stopped"
    fi
done

echo ""
echo "Waiting 10s for Brokers to flush data..."
sleep 10

echo ""
echo "--- Phase 3: Shutdown NameServers ---"
for NAME in rmq-ns1 rmq-ns2 rmq-ns3; do
    if virsh domstate "$NAME" 2>/dev/null | grep -q "running"; then
        echo "  Shutting down ${NAME}..."
        virsh shutdown "$NAME" 2>/dev/null || true
    else
        echo "  ${NAME} already stopped"
    fi
done

echo ""
echo "Waiting 5s for NameServers to stop..."
sleep 5

echo ""
echo "============================================"
echo "  All VMs Stopped"
echo "============================================"
echo ""
virsh list --all 2>/dev/null | grep rmq || true
echo ""
echo "To restart: bash scripts/98-start-all.sh"
