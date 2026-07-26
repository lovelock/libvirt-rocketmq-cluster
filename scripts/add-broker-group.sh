#!/bin/bash
set -euo pipefail

BROKER_NAME="${1:?Usage: $0 <broker-name>}"

POOL="$HOME/rocketmq-vms"
BASE="$POOL/rocketmq-base.qcow2"
TMPD="$HOME/dev/rocketmq/.tmp"
mkdir -p "$TMPD"

NAMESRV_ADDRS="192.168.122.10:9876;192.168.122.11:9876;192.168.122.12:9876"
CONTROLLER_ADDRS="192.168.122.10:9877;192.168.122.11:9877;192.168.122.12:9877"
GATEWAY="192.168.122.1"
DNS="223.5.5.5,8.8.8.8"

# Auto-assign IPs starting from .122.60
LAST_OCTET=$(virsh list --all 2>/dev/null | grep rmq-broker | grep -oP '\.122\.\K\d+' | sort -n | tail -1 || echo "")
if [ -z "$LAST_OCTET" ] || [ "$LAST_OCTET" -lt 60 ]; then
    START_IP=60
else
    START_IP=$((LAST_OCTET + 1))
fi

echo "============================================"
echo "  Adding Broker Group: ${BROKER_NAME}"
echo "============================================"
echo ""

gen_network_config() {
    local IP=$1
    cat << ENDCFG
version: 2
ethernets:
  eth0:
    match: {name: "en*"}
    dhcp4: false
    addresses: [${IP}/24]
    routes:
      - to: default
        via: ${GATEWAY}
    nameservers:
      addresses: [${DNS}]
ENDCFG
}

for r in 0 1; do
    IP="192.168.122.$((START_IP + r))"
    NAME="rmq-${BROKER_NAME}-$((r+1))"

    cat > "$TMPD/broker-user-data" << EOF
#cloud-config
hostname: ${NAME}
manage_etc_hosts: true
write_files:
  - path: /opt/rocketmq/conf/broker.properties
    content: |
      brokerClusterName=DefaultCluster
      brokerName=${BROKER_NAME}
      deleteWhen=04
      fileReservedTime=48
      enableControllerMode=true
      namesrvAddr=${NAMESRV_ADDRS}
      controllerAddr=${CONTROLLER_ADDRS}
      listenPort=10911
      storePathRootDir=/opt/rocketmq/store
      autoCreateTopicEnable=true
      autoCreateSubscriptionGroup=true
      inSyncReplicas=2
      minInSyncReplicas=1
      allAckInSyncStateSet=false
      haMaxTimeSlaveNotCatchup=15000
      flushDiskType=ASYNC_FLUSH
  - path: /etc/systemd/system/rocketmq-broker.service
    content: |
      [Unit]
      Description=Apache RocketMQ Broker
      After=network.target
      [Service]
      Type=simple
      WorkingDirectory=/opt/rocketmq
      Environment="JAVA_OPT_EXT=-Xms512m -Xmx1024m"
      ExecStart=/opt/rocketmq/bin/mqbroker -c /opt/rocketmq/conf/broker.properties
      Restart=on-failure
      RestartSec=10
      [Install]
      WantedBy=multi-user.target
runcmd:
  - mkdir -p /opt/jdk && tar xzf /opt/jdk.tar.gz -C /opt/jdk --strip-components=1 && rm /opt/jdk.tar.gz
  - update-alternatives --install /usr/bin/java java /opt/jdk/bin/java 1
  - update-alternatives --install /usr/bin/javac javac /opt/jdk/bin/javac 1
  - echo 'export JAVA_HOME=/opt/jdk' > /etc/profile.d/java.sh
  - tar xzf /opt/rocketmq.tar.gz -C /opt/ && rm /opt/rocketmq.tar.gz
  - ln -sf /opt/rocketmq-all-5.5.0-bin-release /opt/rocketmq
  - chmod +x /opt/rocketmq/bin/*
  - systemctl daemon-reload
  - systemctl enable --now rocketmq-broker
EOF

    cat > "$TMPD/broker-meta-data" << EOF
instance-id: ${NAME}
local-hostname: ${NAME}
EOF

    gen_network_config $IP > "$TMPD/broker-network-config"

    mkdir -p "$TMPD/iso-$NAME"
    cp "$TMPD/broker-user-data" "$TMPD/iso-$NAME/user-data"
    cp "$TMPD/broker-meta-data" "$TMPD/iso-$NAME/meta-data"
    cp "$TMPD/broker-network-config" "$TMPD/iso-$NAME/network-config"
    xorriso -as mkisofs -o "$POOL/${NAME}-seed.iso" \
        -volid CIDATA -J -r \
        "$TMPD/iso-$NAME/user-data" "$TMPD/iso-$NAME/meta-data" "$TMPD/iso-$NAME/network-config" 2>/dev/null
    rm -rf "$TMPD/iso-$NAME"

    DISK="$POOL/${NAME}.qcow2"
    qemu-img create -f qcow2 -F qcow2 -b "$BASE" "$DISK" 30G 2>/dev/null

    virt-install \
        --name "$NAME" \
        --memory 4096 \
        --vcpus 2 \
        --disk path="$DISK",format=qcow2,bus=virtio \
        --disk path="$POOL/${NAME}-seed.iso",device=cdrom \
        --os-variant ubuntu26.04 \
        --network network=default,model=virtio \
        --import \
        --graphics none \
        --console pty,target_type=serial \
        --noautoconsole 2>/dev/null

    echo "[OK] ${NAME} (${IP})"
done

rm -rf "$TMPD"

echo ""
echo "Broker group '${BROKER_NAME}' launched."
echo "Waiting 20s for Controller to assign roles..."
sleep 20

echo ""
echo "Verify:"
echo "  virsh console rmq-${BROKER_NAME}-1"
echo "  sh bin/mqadmin getSyncStateSet -a 192.168.122.10:9876 -b ${BROKER_NAME}"
