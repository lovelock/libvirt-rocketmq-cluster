# Libvirt + RocketMQ 集群架构与部署经验

---

## 第一部分：架构与调度

### 1. 调度层（VM 放哪台宿主机）

libvirt 本身**不是集群调度器**，它是单机虚拟化管理层。要实现跨主机 VM 调度，需要上层编排系统。

| 方案 | 调度方式 | 适用场景 |
|------|---------|---------|
| **手动** | `virt-install` 在某台宿主机上直接跑 | 小规模开发/测试 |
| **OpenStack Nova** | Nova Scheduler 根据 CPU/内存/亲和性等 filter + weight 选宿主机 | 企业私有云 |
| **KubeVirt** | 复用 kube-scheduler，VM 是 Pod，按 K8s 原生调度逻辑走 | K8s 生态统一管理 |
| **oVirt/RHV** | 有自己的 SPM + 调度策略 | Red Hat 虚拟化平台 |

调度完成后，VM 就绑定在那台宿主机上，除非手动迁移或触发了自动迁移（如 KubeVirt 的 eviction + reschedule，或 OpenStack 的 evacuation）。

KubeVirt 调度流程：
```
VirtualMachine (desired state)
  → VirtualMachineInstance (running VM)
    → Pod (virt-launcher) + libvirtd + QEMU
      → kube-scheduler (初始放置)
```

调度决策因素：
- 节点资源（CPU、内存、大页）
- nodeSelector / nodeAffinity
- podAntiAffinity（HA 分散）
- Taints / Tolerations
- 设备插件（GPU、SR-IOV）

### 2. 单机资源调度（CPU/内存）

libvirt 在**单机内**做资源分配：

**vCPU 分配**：
```xml
<!-- 绑定到物理核 0-3 -->
<vcpu placement='static' cpuset='0-3'>4</vcpu>

<!-- 动态调整（需 numad） -->
<vcpu placement='auto'>4</vcpu>
```

**CPU 限制**：
```xml
<cputune>
  <!-- shares 权重，相对值 -->
  <vcpusched scheduler='fifo' priority='1'/>
  <!-- 给 vCPU 0 固定优先级 -->
</cputune>
```

**NUMA 感知**：
```xml
<numatune>
  <memory mode='strict' nodeset='0'/>
</numatune>
```

**内存限制**：
```xml
<memory unit='GiB'>4</memory>
<maxmemory unit='GiB'>8</maxmemory>
<memtune>
  <hard_limit unit='GiB'>6</hard_limit>
  <soft_limit unit='GiB'>3</soft_limit>
  <swap_hard_limit unit='GiB'>7</swap_hard_limit>
</memtune>
```

这些都是**单机级别**的，没有跨主机的全局调度视图。

### 3. 存储管理（Storage Pool → Volume）

libvirt 用 **Storage Pool → Volume** 两层抽象：

```
Storage Pool（物理存储资源的集合）
  └── Volume（单个虚拟磁盘，如 .qcow2 文件）
```

#### Pool 类型对比

| 类型 | 底层 | 特点 |
|------|------|------|
| **dir** | 本地目录 | 最简单，本项目用的 `~/rocketmq-vms/` |
| **fs/netfs** | NFS/CIFS | 共享存储，支持 live migration |
| **logical** | LVM | 适合块存储，thin provisioning |
| **disk** | 物理磁盘分区 | 整盘 dedicate |
| **iscsi** | iSCSI target | 企业级 SAN |
| **rbd** | Ceph | 分布式存储，高性能 |
| **zfs** | ZFS 文件系统 | 快照、压缩、去重 |

#### 磁盘状态链

```
base.qcow2（base image，只读）
  └── overlay1.qcow2（VM 的运行时磁盘，COW）
        └── overlay2.qcow2（snapshot，可选）
```

- 每个 VM 的磁盘是 overlay chain，变更写在最上层
- **base image 必须在所有宿主机上一致**（否则 live migration 后磁盘找不到 backing file）
- snapshot 是追加一层 overlay，不影响原磁盘

#### qcow2 COW 机制

qcow2 (QEMU Copy-On-Write) 格式：
- 只在写入时分配物理块
- 支持 backing file（增量磁盘）
- 支持 internal snapshot（元数据嵌入文件）和 external snapshot（单独文件）
- 性能开销比 raw 略高，但节省空间

```bash
# 查看磁盘链
qemu-img info --backing-chain vm.qcow2

# 创建 overlay
qemu-img create -f qcow2 -F qcow2 -b base.qcow2 overlay.qcow2

# 创建快照
qemu-img snapshot -c snap1 vm.qcow2
```

### 4. VM 状态管理

| 状态类型 | 存储位置 | 说明 |
|---------|---------|------|
| **VM 定义** | `/etc/libvirt/qemu/` | XML 配置，`virsh define` 后持久化 |
| **运行时状态** | libvirtd 内存 | 进程 PID、CPU 使用率等 |
| **磁盘数据** | storage pool volume | .qcow2 文件 |
| **快照** | 磁盘链 + `/var/lib/libvirt/qemu/snapshot/` | internal snapshot（qcow2 内嵌）或 external snapshot |
| **网络状态** | `/var/lib/libvirt/dnsmasq/` | DHCP 租约、DNS 记录 |

VM 分为 **transient** 和 **persistent**：
- **transient**：只在运行时存在，关机后配置消失
- **persistent**：配置持久化到 `/etc/libvirt/qemu/`，关机后仍可管理
- `virt-install --import` 创建的默认是 transient，`virsh define` 后变 persistent

### 5. 跨主机状态同步

libvirt **不做**跨主机状态同步，需要外部方案：

| 方案 | 原理 | 适用场景 |
|------|------|---------|
| **NFS 共享存储** | 所有宿主机挂同一个 NFS，磁盘文件天然共享，live migration 只迁移内存状态 | 中小规模，简单易部署 |
| **Ceph RBD** | 块设备级别共享，更高性能 | 大规模，高可用 |
| **KubeVirt PV/PVC** | 通过 K8s 的 PersistentVolume 机制管理跨主机存储 | K8s 生态 |
| **OpenStack Cinder** | 统一存储后端 | OpenStack 生态 |

Live migration 流程：
1. 源宿主机开启 dirty RAM 追踪
2. 迭代传输脏页（增量同步）
3. 短暂停机切换（cutover）
4. 目标宿主机接管 VM 进程
5. 需要共享存储，否则磁盘也需要迁移（非常慢）

---

## 第二部分：RocketMQ 集群部署经验

### 6. 架构总览

采用 RocketMQ 5.x **Controller 模式**（基于 DLedger/Raft 的自动主从切换）：

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                       libvirt default 网络                                   │
│                    192.168.122.0/24 (NAT)                                   │
├──────────┬──────────┬──────────┬──────────┬──────────┬──────────┬──────────┤
│ rmq-ns1  │ rmq-ns2  │ rmq-ns3  │broker-a-0│broker-a-1│broker-b-0│broker-b-1│
│ .122.10  │ .122.11  │ .122.12  │ .122.20  │ .122.21  │ .122.30  │ .122.31  │
│NameServer│NameServer│NameServer│ Broker   │ Broker   │ Broker   │ Broker   │
│+Controller│+Controller│+Controller│(auto)   │(auto)    │(auto)    │(auto)    │
│ :9876    │ :9876    │ :9876    │ :10911   │ :10911   │ :10911   │ :10911   │
│ :9877    │ :9877    │ :9877    │          │          │          │          │
├──────────┴──────────┴──────────┴──────────┴──────────┴──────────┴──────────┤
│                    rmq-proxy1 (.122.40)  +  rmq-dash (.122.50)             │
└─────────────────────────────────────────────────────────────────────────────┘
```

| 组件 | 数量 | 说明 |
|------|------|------|
| NameServer + Controller | 3 | 无状态路由 + Raft 选举控制器 |
| Broker | 2 组 × 2 = 4 | 每组 1 master + 1 slave，角色由 Controller 自动分配 |
| Proxy | 1 | 无状态计算层 |
| Dashboard | 1 | Web 管理控制台 |

### 7. 关键坑点与解决方案

#### 7.1 cloud-init seed ISO 文件名
- xorriso 创建的 ISO 必须包含 `user-data`、`meta-data`、`network-config` 三个文件
- 文件名必须是 `user-data` 和 `meta-data`（不是 `ns-user-data` 等）
- `network:` key 嵌在 `#cloud-config` user-data 里**不生效**，必须作为独立 `network-config` 文件放在 ISO 根目录
- `network-config` 格式为 netplan v2 YAML

```yaml
# network-config 示例
version: 2
ethernets:
  eth0:
    match: {name: "en*"}
    dhcp4: false
    addresses: [192.168.122.10/24]
    routes:
      - to: default
        via: 192.168.122.1
    nameservers:
      addresses: [223.5.5.5, 8.8.8.8]
```

#### 7.2 cloud-init 缓存问题
- base image 如果跑过 cloud-init，overlay VM 会继承缓存跳过初始化
- 修复：virt-customize 清理缓存
```bash
virt-customize -a base.qcow2 \
  --run-command "rm -rf /var/lib/cloud/instances /var/lib/cloud/data" \
  --run-command "rm -f /etc/netplan/*.yaml"
```

#### 7.3 virt-customize 代理问题
- supermin/libguestfs 需要干净环境，host 的 `HTTP_PROXY` 会干扰
- 用 `env -i` 绕过：`env -i HOME=$HOME PATH=$PATH sudo virt-customize ...`
- 但 libguestfs 仍可能崩溃，备选方案：SSH 进 VM 操作

#### 7.4 systemd Type=forking vs simple
- RocketMQ 的 `runserver.sh`/`runbroker.sh` 是**前台运行 Java**，不 fork
- systemd **必须用 `Type=simple`**，不能用 `Type=forking`
- 需要加 `WorkingDirectory=/opt/rocketmq` 解决 `dirname $0` 为空问题

```ini
[Service]
Type=simple
WorkingDirectory=/opt/rocketmq
Environment="JAVA_OPT_EXT=-Xms256m -Xmx512m"
ExecStart=/opt/rocketmq/bin/mqnamesrv -c /opt/rocketmq/conf/namesrv.conf
Restart=on-failure
RestartSec=10
```

#### 7.5 JVM 内存限制
- 默认 `-Xms4g -Xmx4g`，VM 内存不够会 OOM
- 通过 systemd `Environment="JAVA_OPT_EXT=-Xms256m -Xmx512m"` 覆盖
- `runserver.sh` 里 `JAVA_OPT="${JAVA_OPT} ${JAVA_OPT_EXT}"`，JVM 取最后出现的值

#### 7.6 Dashboard 部署
- 不需要 Docker，直接用 Java 跑 dashboard JAR（Maven Central: `rocketmq-dashboard:2.0.0`）
- 配置用 `application.yml` 放在外部目录，通过 `--spring.config.additional-location=file:/opt/rocketmq/conf/` 指定
- `namesrvAddrs` 是 YAML 列表格式，不是分号分隔字符串

```yaml
rocketmq:
  config:
    namesrvAddrs:
      - 192.168.122.10:9876
      - 192.168.122.11:9876
      - 192.168.122.12:9876
```

#### 7.7 xorriso 参数
- 正确：`-J -r`（Joliet + Rock Ridge）
- 错误：`-joliet-rock`（会报错）

#### 7.8 Ubuntu 26.04 cloud image
- 默认没有 ubuntu 用户，需要 virt-customize 创建
- SSH key 注入：`--ssh-inject root:file:~/.ssh/id_ed25519.pub`
- 密码设置：`--root-password password:root`

### 8. 端口与资源规划

| 角色 | 端口 | 内存 | JVM 堆 |
|------|------|------|--------|
| NameServer | 9876 (client), 9877 (controller) | 1G | 256-512M |
| Broker | 10911 | 4G | 512M-1G |
| Proxy | 8081 (gRPC) | 2G | 256-512M |
| Dashboard | 8080 (HTTP) | 2G | 128-256M |

### 9. 脚本清单

| 脚本 | 用途 |
|------|------|
| `scripts/00-setup-base.sh` | 创建 base image（virt-customize + SSH key + RocketMQ 二进制） |
| `scripts/01-launch-cluster.sh` | 一键启动完整集群（9 VM） |
| `scripts/add-broker-group.sh` | 动态扩展 broker group |
| `scripts/99-destroy-all.sh` | 销毁所有 VM |

---

## 第三部分：扩展方向

### 共享存储（NFS）→ 支持 live migration

当前方案使用本地 dir pool，VM 磁盘只存在于单台宿主机，无法跨主机迁移。

改造方案：
```bash
# 1. NFS 服务器导出目录
echo "/srv/nfs/kvm *(rw,sync,no_subtree_check)" >> /etc/exports
exportfs -ra

# 2. 所有宿主机挂载
mount -t nfs 192.168.122.1:/srv/nfs/kvm /var/lib/libvirt/images

# 3. libvirt 创建 NFS pool
virsh pool-define-as nfs-pool netfs \
  --source-host 192.168.122.1 \
  --source-path /srv/nfs/kvm \
  --target /var/lib/libvirt/images/nfs-pool
virsh pool-start nfs-pool
virsh pool-autostart nfs-pool
```

### KubeVirt 编排 → 跨主机调度

```
用户创建 VirtualMachine CR
  → virt-controller 观察并创建 VMI
    → kube-scheduler 选宿主机
      → virt-handler 启动 virt-launcher Pod
        → libvirtd 启动 VM
```

核心组件：
- **virt-controller**：集群级生命周期管理
- **virt-handler**：每节点守护进程，管理 VM 运行时
- **virt-launcher**：包裹 VM 的 Pod

### Ceph 替代本地存储

```bash
# libvirt 创建 RBD pool
virsh pool-define-as ceph-pool rbd \
  --source-host 192.168.122.100 \
  --source-name kube
virsh pool-start ceph-pool

# 创建 volume
virsh vol-create-as ceph-pool vm-disk.qcow2 30G --format rbd
```

Ceph 优势：
- 分布式块存储，天然多宿主机共享
- 副本机制保证数据高可用
- 性能随节点数线性扩展
- 支持 thin provisioning
