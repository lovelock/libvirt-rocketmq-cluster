# RocketMQ 本地集群部署经验

## 架构
- 3 NameServer（内嵌 Controller + DLedger Raft）
- 2 Broker Group（每组 master+slave，Controller 自动分配 brokerId）
- 1 Proxy + 1 Dashboard
- 基于 libvirt/KVM + Ubuntu 26.04 cloud image + cloud-init

## 网络
- libvirt default NAT: 192.168.122.0/24
- 静态 IP 通过 cloud-init `network-config` 文件配置（非 user-data 内嵌）
- 存储池: ~/rocketmq-vms/

## 关键坑点与解决方案

### 1. cloud-init seed ISO 文件名
- xorriso 创建的 ISO 必须包含 `user-data`、`meta-data`、`network-config` 三个文件
- 文件名必须是 `user-data` 和 `meta-data`（不是 ns-user-data 等）
- `network:` key 嵌在 `#cloud-config` user-data 里不生效，必须作为独立 `network-config` 文件放在 ISO 根目录
- 格式为 netplan v2 YAML

### 2. cloud-init 缓存问题
- base image 如果跑过 cloud-init，overlay VM 会继承缓存跳过初始化
- 修复: virt-customize 清理 `/var/lib/cloud` 和 `/etc/netplan/*.yaml`

### 3. virt-customize 代理问题
- supermin/libguestfs 需要干净环境，host 的 HTTP_PROXY 会干扰
- 用 `env -i HOME=$HOME PATH=$PATH sudo virt-customize ...` 绕过
- 但 libguestfs 仍可能崩溃，备选方案: SSH 进 VM 操作

### 4. systemd Type=forking vs simple
- RocketMQ 的 `runserver.sh`/`runbroker.sh` 是前台运行 Java，不 fork
- systemd 必须用 `Type=simple`，不能用 `Type=forking`
- 需要加 `WorkingDirectory=/opt/rocketmq` 解决 `dirname $0` 为空问题

### 5. JVM 内存限制
- 默认 -Xms4g -Xmx4g，VM 内存不够会 OOM
- 通过 systemd `Environment="JAVA_OPT_EXT=-Xms256m -Xmx512m"` 覆盖
- runserver.sh 里 `JAVA_OPT="${JAVA_OPT} ${JAVA_OPT_EXT}"`，JVM 取最后出现的值

### 6. Dashboard 部署
- 不需要 Docker，直接用 Java 跑 dashboard JAR (Maven Central: rocketmq-dashboard:2.0.0)
- 配置用 `application.yml` 放在外部目录，通过 `--spring.config.additional-location=file:/opt/rocketmq/conf/` 指定
- namesrvAddrs 是 YAML 列表格式，不是分号分隔字符串

### 7. xorriso 参数
- 正确: `-J -r`（Joliet + Rock Ridge）
- 错误: `-joliet-rock`（会报错）
- USTC 镜像 403，wget 被拦截，回退到官方 cloud-images.ubuntu.com

### 8. Ubuntu 26.04 cloud image
- 默认没有 ubuntu 用户，需要 virt-customize 创建
- SSH key 注入: `--ssh-inject root:file:~/.ssh/id_ed25519.pub`
- 密码设置: `--root-password password:root`

## 端口规划
| 角色 | 端口 |
|------|------|
| NameServer | 9876 (client), 9877 (controller) |
| Broker | 10911 |
| Proxy | 8081 |
| Dashboard | 8080 |

## VM 内存分配
| 角色 | 内存 | 说明 |
|------|------|------|
| NameServer | 1024MB | JVM 堆限制 256-512MB |
| Broker | 4096MB | JVM 堆限制 512-1024MB |
| Proxy | 2048MB | JVM 堆限制 256-512MB |
| Dashboard | 2048MB | JVM 堆限制 128-256MB |

## 脚本清单
- `scripts/00-setup-base.sh` — 创建 base image（virt-customize + SSH key + RocketMQ 二进制）
- `scripts/01-launch-cluster.sh` — 一键启动完整集群
- `scripts/add-broker-group.sh` — 动态扩展 broker group
- `scripts/remove-broker-group.sh` — 删除 broker group
- `scripts/98-stop-all.sh` — 优雅关闭所有 VM
- `scripts/98-start-all.sh` — 启动所有 VM
- `scripts/99-destroy-all.sh` — 销毁所有 VM

## RocketMQ 生产者/消费者经验

### Producer 容错配置
- 默认 `sendMsgTimeout=3000ms` 太短，broker 短暂不可用就超时
- 默认 `retryTimesWhenSendFailed=2` 重试次数不足
- 建议配置：`sendMsgTimeout=10000`，`retryTimesWhenSendFailed=3`
- 异常要 catch 住，不能直接中断程序

### Consumer Group
- Consumer group 是自动创建的，无需预创建
- 同一 group 内负载均衡（每条消息只被一个实例消费）
- 不同 group 独立消费（广播）
- **安全隐患**：默认谁都能消费，生产环境必须开启 ACL

### ACL 安全加固
- `broker.properties` 配置 `aclEnable=true`
- `plain_acl.yml` 配置 accessKey/secretKey + topic 权限（PUB/SUB）
- 客户端连接时带 `AclClientRPCHook`

### Broker 宕机行为
- NameServer 检测 broker 宕机需要心跳超时（默认 30s）
- 期间 producer 路由缓存未更新，仍会往宕机 broker 发消息
- Controller 模式下 master 宕机后 slave 自动提升（~10s）

## 存量系统对比（mcq/qservice）
- mcq：memcached 协议 + BDB，无副本，无回放，4K+ 性能差，创始人已离职
- qservice：Go mcq 协议层 + Kafka 0.11，重启丢数据（内存缓存），DBA 无改造能力
- 共性：可观测性差、无人维护、不可演进

### mcq 问题
- 用 DNS 做服务发现，节点挂了 DNS 不感知，客户端轮询拿到死节点后重试才成功
- 本质是上一个时代的架构：没有服务注册、没有健康检查、没有实时摘除
- qservice 也继承了这个问题（虽然换了 Kafka 后端，协议层还是老的）
- `get test_key#aaa` 返回 `test_key`（原始 key，不带后缀）
- Java mc 客户端校验返回 key 是否匹配 → `test_key` ≠ `test_key#aaa` → 拒绝处理
- qservice 修复：返回带后缀的 key（`test_key#aaa`），但破坏了 mcq 原始协议
- Go mc 客户端把 `get` 内部实现为 `gets`，mcq 未实现该命令直接报错

### qservice 问题
- 没有 4K 长度限制（比 mcq 好）
- 核心问题：DBA 团队不可控，出问题只会重启，重启又丢数据
- mcq 遗留 bug 也只能手动处理

## RocketMQ vs Kafka vs RabbitMQ 选型
- Kafka：纯日志管道，吞吐最高（20-50万 TPS），但功能单一
- RocketMQ：业务消息中间件，吞吐够用（10万+ TPS），功能丰富（事务/延迟/过滤/轨迹）
- RabbitMQ：轻量级 AMQP，单机吞吐最低（1万 TPS），适合小规模
- 推荐：业务消息选 RocketMQ，日志管道选 Kafka

## PHP 接入方案
- 官方 PHP 客户端：`zhaohai/rocketmq-client-php`，基于 gRPC，要求 PHP 7.4+
- 线上 PHP 7.1（EOL），无法直接用官方客户端
- 推荐方案：Sidecar 代理（Go/Java 暴露 HTTP API，PHP 通过 curl/Guzzle 调用）
- 无侵入，不动现有 PHP 代码，后续升级 PHP 时可切原生客户端

## Dashboard 部署
- 无状态，只要能访问 NameServer 就行
- 生产环境可部署在 K8s（Deployment + Service），不需要和 Broker 同机

## FLUSH_SLAVE_TIMEOUT 行为
- 消息已写入 master CommitLog（数据不丢），只是等 slave 同步超时
- 单节点 broker 运行时会一直报这个 WARN
- 加 slave 节点后正常，配置 `inSyncReplicas=2` + `minInSyncReplicas=1`
