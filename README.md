# RocketMQ 5.x KRaft Cluster on Libvirt

使用 libvirt/KVM + Ubuntu 26.04 cloud images + cloud-init 部署 RocketMQ 5.5.0 Controller 模式集群。

## 架构

```
Host (192.168.122.1)
  └── default 网络 (192.168.122.0/24, NAT)
        ├── rmq-ns1        192.168.122.10  NameServer + Controller
        ├── rmq-ns2        192.168.122.11  NameServer + Controller
        ├── rmq-ns3        192.168.122.12  NameServer + Controller
        ├── rmq-broker-a-1 192.168.122.20  Broker (group-a, auto master/slave)
        ├── rmq-broker-a-2 192.168.122.21  Broker (group-a)
        ├── rmq-broker-b-1 192.168.122.30  Broker (group-b)
        ├── rmq-broker-b-2 192.168.122.31  Broker (group-b)
        ├── rmq-proxy1     192.168.122.40  Proxy (gRPC)
        └── rmq-dash       192.168.122.50  Dashboard
```

- 3 NameServer + Controller（DLedger/Raft 自动主从切换）
- 2 Broker Groups（每组 master+slave，角色由 Controller 自动分配）
- 1 Proxy + 1 Dashboard
- RocketMQ 5.5.0, OpenJDK 21, Ubuntu 26.04 LTS

## 快速开始

```bash
# 1. 构建 base image
bash scripts/00-setup-base.sh

# 2. 一键启动集群（NameServer → Broker → Proxy → Dashboard）
bash scripts/01-launch-cluster.sh

# 3. 验证
ssh root@192.168.122.10 'cd /opt/rocketmq && sh bin/mqadmin clusterList -n 192.168.122.10:9876'
```

Dashboard: http://192.168.122.50:8080

## 日常运维

```bash
bash scripts/98-start-all.sh    # 启动所有 VM
bash scripts/98-stop-all.sh     # 优雅关闭
bash scripts/99-destroy-all.sh  # 销毁所有 VM + 清理磁盘
```

## 动态扩缩容

```bash
bash scripts/add-broker-group.sh broker-c    # 新增 broker 组
bash scripts/remove-broker-group.sh broker-c # 删除 broker 组
```

## 端口

| 服务 | 端口 |
|------|------|
| NameServer (client) | 9876 |
| NameServer (controller) | 9877 |
| Broker | 10911 |
| Proxy | 8081 |
| Dashboard | 8080 |

## 依赖

下载后放到项目根目录：

| 资源 | 地址 |
|------|------|
| RocketMQ 5.5.0 | https://archive.apache.org/dist/rocketmq/5.5.0/rocketmq-all-5.5.0-bin-release.zip |
| RocketMQ Dashboard | https://repo1.maven.org/maven2/org/apache/rocketmq/rocketmq-dashboard/2.0.0/rocketmq-dashboard-2.0.0.jar |

## 与 Kafka 集群的差异

| | RocketMQ | Kafka |
|--|----------|-------|
| 模式 | Controller (DLedger/Raft) 自动主从切换 | KRaft (无 ZooKeeper) |
| 组件 | NameServer + Broker + Proxy + Dashboard | Controller + Broker + UI |
| 路由 | NameServer 无状态，Broker 心跳上报 | Controller 选举元数据 |
| 网络 | 192.168.122.0/24 (libvirt default) | 192.168.123.0/24 (kafka-net) |

## 踩坑记录

详见 [MEMORY.md](MEMORY.md) 和 [PLAN.md](PLAN.md)。
