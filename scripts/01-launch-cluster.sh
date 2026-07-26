#!/bin/bash
set -euo pipefail

POOL="$HOME/rocketmq-vms"
BASE="$POOL/rocketmq-base.qcow2"
TMPD="$HOME/dev/rocketmq/.tmp"
mkdir -p "$TMPD"

# Network config
NS_IPS=("192.168.122.10" "192.168.122.11" "192.168.122.12")
NS_IDS=("n0" "n1" "n2")
CONTROLLER_PEERS="n0-192.168.122.10:9877;n1-192.168.122.11:9877;n2-192.168.122.12:9877"
NAMESRV_ADDRS="192.168.122.10:9876;192.168.122.11:9876;192.168.122.12:9876"
CONTROLLER_ADDRS="192.168.122.10:9877;192.168.122.11:9877;192.168.122.12:9877"
GATEWAY="192.168.122.1"
DNS="223.5.5.5,8.8.8.8"

# Broker groups
BROKER_GROUPS=("broker-a" "broker-b")
BROKER_IPS=( "192.168.122.20" "192.168.122.21" "192.168.122.30" "192.168.122.31" )

# Helper functions
create_seed_iso() {
    local NAME=$1 USER_DATA=$2 META_DATA=$3 NETWORK_CONFIG=$4 OUTPUT=$5
    mkdir -p "$TMPD/iso-$NAME"
    cp "$USER_DATA" "$TMPD/iso-$NAME/user-data"
    cp "$META_DATA" "$TMPD/iso-$NAME/meta-data"
    cp "$NETWORK_CONFIG" "$TMPD/iso-$NAME/network-config"
    xorriso -as mkisofs -o "$OUTPUT" \
        -volid CIDATA -J -r \
        "$TMPD/iso-$NAME/user-data" "$TMPD/iso-$NAME/meta-data" "$TMPD/iso-$NAME/network-config" 2>/dev/null
    rm -rf "$TMPD/iso-$NAME"
}

launch_vm() {
    local NAME=$1 MEMORY=$2 VCPUS=$3 DISK_SIZE=$4 SEED_ISO=$5
    local DISK="$POOL/${NAME}.qcow2"

    qemu-img create -f qcow2 -F qcow2 -b "$BASE" "$DISK" "${DISK_SIZE}G" 2>/dev/null

    virt-install \
        --name "$NAME" \
        --memory "$MEMORY" \
        --vcpus "$VCPUS" \
        --disk path="$DISK",format=qcow2,bus=virtio \
        --disk path="$SEED_ISO",device=cdrom \
        --os-variant ubuntu26.04 \
        --network network=default,model=virtio \
        --import \
        --graphics none \
        --console pty,target_type=serial \
        --noautoconsole 2>/dev/null
}

gen_network_config() {
    local IP=$1
    cat << EOF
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
EOF
}

echo "============================================"
echo "  RocketMQ 5.x Controller Cluster Launch"
echo "============================================"
echo ""

# ============================================================
# Phase 1: Launch 3 NameServers with Controller
# ============================================================
echo "--- Phase 1: Launching NameServers with Controller ---"

for i in 0 1 2; do
    NAME="rmq-ns$((i+1))"
    IP="${NS_IPS[$i]}"
    SELF_ID="${NS_IDS[$i]}"

    cat > "$TMPD/ns-user-data" << EOF
#cloud-config
hostname: ${NAME}
manage_etc_hosts: true
write_files:
  - path: /opt/rocketmq/conf/namesrv.conf
    content: |
      listenPort = 9876
      enableControllerInNamesrv = true
      controllerDLegerGroup = controller-group1
      controllerDLegerPeers = ${CONTROLLER_PEERS}
      controllerDLegerSelfId = ${SELF_ID}
  - path: /etc/systemd/system/rocketmq-namesrv.service
    content: |
      [Unit]
      Description=Apache RocketMQ NameServer
      After=network.target
      [Service]
      Type=simple
      WorkingDirectory=/opt/rocketmq
      Environment="JAVA_OPT_EXT=-Xms256m -Xmx512m"
      ExecStart=/opt/rocketmq/bin/mqnamesrv -c /opt/rocketmq/conf/namesrv.conf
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
  - systemctl enable --now rocketmq-namesrv
EOF

    cat > "$TMPD/ns-meta-data" << EOF
instance-id: ${NAME}
local-hostname: ${NAME}
EOF

    gen_network_config $IP > "$TMPD/ns-network-config"

    create_seed_iso "$NAME" "$TMPD/ns-user-data" "$TMPD/ns-meta-data" "$TMPD/ns-network-config" "$POOL/${NAME}-seed.iso"
    launch_vm "$NAME" 1024 1 10 "$POOL/${NAME}-seed.iso"
    echo "[OK] ${NAME} (${IP})"
done

echo ""
echo "Waiting 40s for NameServer Raft leader election..."
sleep 40

# ============================================================
# Phase 2: Launch Brokers (2 groups x 2 replicas)
# ============================================================
echo ""
echo "--- Phase 2: Launching Brokers ---"

BROKER_IDX=0
for g in 0 1; do
    GROUP="${BROKER_GROUPS[$g]}"
    for r in 0 1; do
        IP="${BROKER_IPS[$BROKER_IDX]}"
        NAME="rmq-${GROUP}-$((r+1))"
        BROKER_IDX=$((BROKER_IDX + 1))

        cat > "$TMPD/broker-user-data" << EOF
#cloud-config
hostname: ${NAME}
manage_etc_hosts: true
write_files:
  - path: /opt/rocketmq/conf/broker.properties
    content: |
      brokerClusterName=DefaultCluster
      brokerName=${GROUP}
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

        create_seed_iso "$NAME" "$TMPD/broker-user-data" "$TMPD/broker-meta-data" "$TMPD/broker-network-config" "$POOL/${NAME}-seed.iso"
        launch_vm "$NAME" 4096 2 30 "$POOL/${NAME}-seed.iso"
        echo "[OK] ${NAME} (${IP}) - group: ${GROUP}"
    done
done

echo ""
echo "Waiting 30s for Brokers to register with Controller..."
sleep 30

# ============================================================
# Phase 3: Launch Proxy
# ============================================================
echo ""
echo "--- Phase 3: Launching Proxy ---"

cat > "$TMPD/proxy-user-data" << EOF
#cloud-config
hostname: rmq-proxy1
manage_etc_hosts: true
write_files:
  - path: /opt/rocketmq/conf/rmq-proxy.json
    content: |
      {
        "rocketMQClusterName": "DefaultCluster",
        "namesrvAddr": "${NAMESRV_ADDRS}"
      }
  - path: /etc/systemd/system/rocketmq-proxy.service
    content: |
      [Unit]
      Description=Apache RocketMQ Proxy
      After=network.target
      [Service]
      Type=simple
      WorkingDirectory=/opt/rocketmq
      Environment="JAVA_OPT_EXT=-Xms256m -Xmx512m"
      ExecStart=/opt/rocketmq/bin/mqproxy -n ${NAMESRV_ADDRS} -pc /opt/rocketmq/conf/rmq-proxy.json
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
  - systemctl enable --now rocketmq-proxy
EOF

cat > "$TMPD/proxy-meta-data" << EOF
instance-id: rmq-proxy1
local-hostname: rmq-proxy1
EOF

gen_network_config 192.168.122.40 > "$TMPD/proxy-network-config"

create_seed_iso "rmq-proxy1" "$TMPD/proxy-user-data" "$TMPD/proxy-meta-data" "$TMPD/proxy-network-config" "$POOL/rmq-proxy1-seed.iso"
launch_vm "rmq-proxy1" 2048 1 10 "$POOL/rmq-proxy1-seed.iso"
echo "[OK] rmq-proxy1 (192.168.122.40)"

# ============================================================
# Phase 4: Launch Dashboard
# ============================================================
echo ""
echo "--- Phase 4: Launching Dashboard ---"

cat > "$TMPD/dash-user-data" << EOF
#cloud-config
hostname: rmq-dash
manage_etc_hosts: true
write_files:
  - path: /opt/rocketmq/conf/application.yml
    content: |
      rocketmq:
        config:
          namesrvAddrs:
$(for addr in $(echo "$NAMESRV_ADDRS" | tr ';' ' '); do echo "            - $addr"; done)
          enableDashBoardCollect: true
          dataPath: /tmp/rocketmq-console/data
          loginRequired: false
          useTLS: false
  - path: /etc/systemd/system/rocketmq-dashboard.service
    content: |
      [Unit]
      Description=RocketMQ Dashboard
      After=network.target
      [Service]
      Type=simple
      WorkingDirectory=/opt/rocketmq
      Environment="JAVA_OPT_EXT=-Xms128m -Xmx256m"
      ExecStart=/usr/bin/java -jar /opt/rocketmq/lib/rocketmq-dashboard.jar --spring.config.additional-location=file:/opt/rocketmq/conf/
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
  - mv /opt/rocketmq-dashboard.jar /opt/rocketmq/lib/rocketmq-dashboard.jar
  - systemctl daemon-reload
  - systemctl enable --now rocketmq-dashboard
EOF

cat > "$TMPD/dash-meta-data" << EOF
instance-id: rmq-dash
local-hostname: rmq-dash
EOF

gen_network_config 192.168.122.50 > "$TMPD/dash-network-config"

create_seed_iso "rmq-dash" "$TMPD/dash-user-data" "$TMPD/dash-meta-data" "$TMPD/dash-network-config" "$POOL/rmq-dash-seed.iso"
launch_vm "rmq-dash" 2048 1 10 "$POOL/rmq-dash-seed.iso"
echo "[OK] rmq-dash (192.168.122.50)"

# ============================================================
# Summary
# ============================================================
echo ""
echo "============================================"
echo "  Cluster Launch Complete!"
echo "============================================"
echo ""
echo "VMs:"
virsh list --all 2>/dev/null | grep rmq || true
echo ""
echo "Dashboard: http://192.168.122.50:8080"
echo ""
echo "Verify cluster:"
echo "  virsh console rmq-broker-a-1"
echo "  cd /opt/rocketmq && sh bin/mqadmin clusterList -n ${NAMESRV_ADDRS}"
echo ""
echo "Check master/slave assignment:"
echo "  sh bin/mqadmin getSyncStateSet -a 192.168.122.10:9876 -b broker-a"
