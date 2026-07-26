# RocketMQ 5.x 生产级 VM 集群部署方案（Controller 自动主从切换）

## 1. 架构总览

采用 RocketMQ 5.x **Controller 模式**（基于 DLedger/Raft 的自动主从切换），
Broker 不再手动指定 master/slave 角色，由 Controller 通过 Raft 选举自动分配，
master 宕机后自动从 SyncStateSet 中选举新 master，无需人工干预。

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                       libvirt default 网络                                   │
│                    192.168.122.0/24 (NAT)                                   │
├──────────┬──────────┬──────────┬──────────┬──────────┬──────────┬──────────┤
│ rmq-ns1  │ rmq-ns2  │ rmq-ns3  │broker-a-0│broker-a-1│broker-b-0│broker-b-1│
│ .122.10  │ .122.11  │ .122.12  │ .122.20  │ .122.21  │ .122.30  │ .122.31  │
│          │          │          │          │          │          │          │
│NameServer│NameServer│NameServer│ Broker   │ Broker   │ Broker   │ Broker   │
│+Controller│+Controller│+Controller│(auto)   │(auto)    │(auto)    │(auto)    │
│ :9876    │ :9876    │ :9876    │ :10911   │ :10911   │ :10911   │ :10911   │
│ :9877    │ :9877    │ :9877    │          │          │          │          │
├──────────┴──────────┴──────────┴──────────┴──────────┴──────────┴──────────┤
│                    rmq-proxy1 (.122.40)  +  rmq-dash (.122.50)             │
└─────────────────────────────────────────────────────────────────────────────┘
                                     ↑
                         scripts/add-broker-group.sh
                         随时动态扩展新 Broker 组
```

### 核心机制

| 概念 | 说明 |
|------|------|
| Controller | 基于 DLedger (Raft) 的选举组件，嵌入 NameServer，负责 master 选举 |
| SyncStateSet | 与 master 数据同步的 slave 集合，新 master 从此集合中选出 |
| AutoSwitchHAService | 新 HA 服务，支持 master/slave 角色动态切换 |
| enableControllerMode | Broker 开关，开启后 brokerId/brokerRole 由 Controller 分配 |

### 与传统模式的区别

| | 传统 Master-Slave | Controller 模式 |
|--|-------------------|-----------------|
| 角色分配 | 手动指定 brokerId=0/1 | Controller 自动分配 |
| 故障切换 | 需人工干预 | 自动从 SyncStateSet 选举 |
| 扩展方式 | 手动配置每台 broker | 新 broker 启动即自动注册 |
| NameServer 数量 | 1 个即可 | 需 3 个（Raft 多数派） |

## 2. 组件说明

| 组件 | 数量 | 说明 |
|------|------|------|
| NameServer + Controller | 3 | 无状态路由 + Raft 选举控制器（嵌入模式） |
| Broker | 2 组 x 2 = 4 | 每组 1 master + 1 slave，角色由 Controller 自动分配 |
| Proxy | 1 | 无状态计算层，客户端通过它收发消息 |
| Dashboard | 1 | Web 管理控制台 |

## 3. 目录结构

```
~/rocketmq-vms/                          # VM 存储目录（libvirt 存储池）
├── ubuntu-resolute-cloud.qcow2          # Ubuntu 25.10 云镜像
└── rocketmq-base.qcow2                 # 基础镜像（Ubuntu + JDK + RocketMQ）

/home/frost/dev/rocketmq/
├── PLAN.md
├── rocketmq-all-5.5.0-bin-release/      # RocketMQ 二进制包
└── scripts/
    ├── 00-setup-base.sh                 # 下载基础镜像 + 创建存储池（一次性）
    ├── 01-launch-cluster.sh             # 一键启动整个集群
    ├── add-broker-group.sh              # 动态添加新 Broker 组
    └── 99-destroy-all.sh                # 一键销毁所有 VM
```

## 4. 网络规划

| VM | IP | 角色 | 端口 |
|----|-----|------|------|
| rmq-ns1 | 192.168.122.10 | NameServer + Controller (n0) | 9876, 9877 |
| rmq-ns2 | 192.168.122.11 | NameServer + Controller (n1) | 9876, 9877 |
| rmq-ns3 | 192.168.122.12 | NameServer + Controller (n2) | 9876, 9877 |
| rmq-broker-a-0 | 192.168.122.20 | Broker (broker-a, auto) | 10911 |
| rmq-broker-a-1 | 192.168.122.21 | Broker (broker-a, auto) | 10911 |
| rmq-broker-b-0 | 192.168.122.30 | Broker (broker-b, auto) | 10911 |
| rmq-broker-b-1 | 192.168.122.31 | Broker (broker-b, auto) | 10911 |
| rmq-proxy1 | 192.168.122.40 | Proxy | 8081(gRPC) |
| rmq-dash | 192.168.122.50 | Dashboard | 8080 |

> 动态添加的 Broker 组 IP 从 `.122.60` 开始自动递增

## 5. 资源分配

| VM | vCPU | 内存 | 磁盘 |
|----|------|------|------|
| rmq-ns{1,2,3} | 1 | 1G | 10G |
| rmq-broker-* | 2 | 4G | 30G |
| rmq-proxy1 | 1 | 2G | 10G |
| rmq-dash | 1 | 1G | 10G |
| **初始合计** | **12** | **16G** | **110G** |

## 6. 关键配置详解

### 6.1 NameServer + Controller（嵌入模式）

每个 NameServer 同时运行 Controller，3 个节点通过 DLedger Raft 保证选举一致性。

```properties
# namesrv.conf（3 个节点共用，仅 selfId 不同）
listenPort = 9876
enableControllerInNamesrv = true
controllerDLegerGroup = controller-group1
controllerDLegerPeers = n0-192.168.122.10:9877;n1-192.168.122.11:9877;n2-192.168.122.12:9877
controllerDLegerSelfId = n0    # 每个节点不同: n0/n1/n2
```

### 6.2 Broker（Controller 模式）

Broker 启动时不指定 `brokerId` 和 `brokerRole`，由 Controller 自动分配。

```properties
# broker.properties（所有 broker 共用模板，brokerName 不同）
brokerClusterName=DefaultCluster
brokerName=broker-a                # 每组唯一: broker-a / broker-b
# brokerId 和 brokerRole 不配置！由 Controller 自动分配
namesrvAddr=192.168.122.10:9876;192.168.122.11:9876;192.168.122.12:9876
controllerAddr=192.168.122.10:9877;192.168.122.11:9877;192.168.122.12:9877
enableControllerMode=true         # 开启 Controller 模式
listenPort=10911
storePathRootDir=/opt/rocketmq/store
autoCreateTopicEnable=true
autoCreateSubscriptionGroup=true
inSyncReplicas=2                  # 同步副本数（含 master）
minInSyncReplicas=1               # 最小同步副本数
allAckInSyncStateSet=false        # true 则需所有 SyncStateSet 副本 ACK
haMaxTimeSlaveNotCatchup=15000    # slave 追不上 master 的最大时间(ms)
flushDiskType=ASYNC_FLUSH
deleteWhen=04
fileReservedTime=48
```

### 6.3 Proxy

```json
{
  "rocketMQClusterName": "DefaultCluster",
  "namesrvAddr": "192.168.122.10:9876;192.168.122.11:9876;192.168.122.12:9876"
}
```

## 7. 动态扩展

### 添加新 Broker 组

```bash
bash scripts/add-broker-group.sh broker-c
```

脚本自动：
1. 分配 2 个可用 IP（master + slave）
2. 创建 2 个 VM 的 overlay disk + cloud-init ISO
3. 注入 Broker 配置（`brokerName=broker-c`, `enableControllerMode=true`）
4. 启动 2 个 VM，Broker 自动向 Controller 注册
5. Controller 自动分配 brokerId 和 master/slave 角色
6. 验证注册成功

### 自动注册机制

新 Broker 启动后的注册流程：
```
1. Broker 启动 → 连接 NameServer
2. 向 Controller 注册 → 获取 brokerId 和 master 地址
3. 若被分配为 slave → 连接 master 进行 HA 同步
4. 若被分配为 master → 等待 slave 连接
5. 向 NameServer 注册路由信息
6. 完成，出现在集群中
```

**无需修改任何已有配置**，只需 `namesrvAddr` 和 `controllerAddr` 正确即可。

## 8. 工作流程

### Step 1: 准备基础镜像（一次性）
```bash
bash scripts/00-setup-base.sh
```

### Step 2: 一键启动集群
```bash
bash scripts/01-launch-cluster.sh
```

启动顺序：
```
1. NameServer x3（等待 Raft 选出 Leader Controller）
   ↓ ~40s
2. Broker x4（2 组，每组 master+slave，Controller 自动分配角色）
   ↓ ~30s
3. Proxy + Dashboard
```

## 9. Dashboard 管理控制台

```bash
docker run -d --name rocketmq-dashboard \
  -e "JAVA_OPTS=-Drocketmq.namesrv.addr=192.168.122.10:9876;192.168.122.11:9876;192.168.122.12:9876" \
  -p 8080:8080 \
  -t apacherocketmq/rocketmq-dashboard:latest
```

访问 `http://192.168.122.50:8080`

| 功能模块 | 说明 |
|---------|------|
| 驾驶舱 | 查看 Broker 消息量概览 |
| 集群 | 集群分布、Broker 配置、运行时信息、SyncStateSet 状态 |
| Topic | 搜索/筛选/删除/更新 Topic，消息路由，发送测试消息 |
| Consumer | 搜索/删除/新增消费者组，消费详情，消费进度重置 |
| 消息 | 消息记录、死信消息、消息轨迹 |

## 10. 验证故障切换

```bash
# 1. 查看当前 master
virsh console rmq-broker-a-1
cd /opt/rocketmq
sh bin/mqadmin getSyncStateSet -a 192.168.122.10:9876 -b broker-a

# 2. Kill master 进程
kill $(cat /var/run/mqbroker.pid)

# 3. 等待 ~10s，Controller 检测到 master 心跳超时
# 4. 查看新 master
sh bin/mqadmin getSyncStateSet -a 192.168.122.10:9876 -b broker-a
# 输出: broker-a master=broker-a-1 (自动切换!)
```

## 11. 管理命令

```bash
# 查看 VM 状态
virsh list --all | grep rmq

# 连接 VM 控制台
virsh console rmq-ns1

# 启停 VM
virsh start rmq-ns1
virsh shutdown rmq-ns1

# 动态添加 Broker 组
bash scripts/add-broker-group.sh broker-c

# 一键销毁全部
bash scripts/99-destroy-all.sh
```

## 12. 注意事项

- **NameServer 必须 3 个**：Controller 依赖 Raft 多数派，3 节点可容忍 1 个故障
- **Broker brokerId/brokerRole 不要手动配**：Controller 模式下由 Controller 自动分配
- **Controller 故障影响**：Controller 全部宕机只影响 failover 能力，不影响现有集群读写
- **磁盘空间**：Controller 日志和 Broker epoch 文件非常重要，不可删除
- **生产环境建议**：`allAckInSyncStateSet=true` + `minInSyncReplicas=1` 保证数据不丢
- **JVM 内存**：Broker 建议 4G+
- **Dashboard**：需要 Docker
