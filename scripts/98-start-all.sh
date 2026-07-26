#!/bin/bash
set -euo pipefail

echo "============================================"
echo "  Start All RocketMQ VMs"
echo "============================================"
echo ""

# Start order: NameServers → Brokers → Proxy/Dashboard

echo "--- Phase 1: Start NameServers ---"
for NAME in rmq-ns1 rmq-ns2 rmq-ns3; do
    if ! virsh domstate "$NAME" 2>/dev/null | grep -q "running"; then
        echo "  Starting ${NAME}..."
        virsh start "$NAME" 2>/dev/null || true
    else
        echo "  ${NAME} already running"
    fi
done

echo ""
echo "Waiting 20s for NameServers to elect Controller leader..."
sleep 20

echo ""
echo "--- Phase 2: Start Brokers ---"
for NAME in $(virsh list --all 2>/dev/null | grep rmq-broker | awk '{print $2}' | sort); do
    if ! virsh domstate "$NAME" 2>/dev/null | grep -q "running"; then
        echo "  Starting ${NAME}..."
        virsh start "$NAME" 2>/dev/null || true
    else
        echo "  ${NAME} already running"
    fi
done

echo ""
echo "Waiting 15s for Brokers to register with Controller..."
sleep 15

echo ""
echo "--- Phase 3: Start Proxy & Dashboard ---"
for NAME in rmq-proxy1 rmq-dash; do
    if ! virsh domstate "$NAME" 2>/dev/null | grep -q "running"; then
        echo "  Starting ${NAME}..."
        virsh start "$NAME" 2>/dev/null || true
    else
        echo "  ${NAME} already running"
    fi
done

echo ""
echo "Waiting 5s for services to start..."
sleep 5

echo ""
echo "============================================"
echo "  All VMs Started"
echo "============================================"
echo ""
virsh list --all 2>/dev/null | grep rmq || true
echo ""

echo "Verify cluster:"
echo "  ssh root@192.168.122.10 'cd /opt/rocketmq && sh bin/mqadmin clusterList -n 192.168.122.10:9876'"
echo ""
echo "Check data persistence:"
echo "  ssh root@192.168.122.10 'cd /opt/rocketmq && sh bin/mqadmin topicStatus -n 192.168.122.10:9876 -t test-rocketmq-001'"
