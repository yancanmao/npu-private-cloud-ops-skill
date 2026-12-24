# Coder、KubeRay 与 Ray 运维

## 工作区调度与启动恢复

先读 [共享案例检索说明](knowledge-base.md)，按症状查 `自动选机` 或 `already exists`。同一平台可以并存直接创建 Deployment 的 Devbox 和由 RayCluster 管理的工作区。先看实际模板版本、资源类型与 ownerReferences，再选检查路径。

| 现象 | 最小核对范围 | 判断与动作 |
| --- | --- | --- |
| 新工作区已有显存占用 | 同一时刻的设备 UUID、进程 cgroup、Pod UID、节点及卡申请 | 将宿主机进程与容器归属对齐。显存阈值仅作提示，无法确认归属时保留未知。 |
| 有未绑定的卡仍然 Pending | schedulerName、队列、PodGroup、节点组、资源请求和 FailedScheduling 事件 | 区分池外、资源不足和排队。核实调度器加载的配置，分别测池外拒绝与池内自动选择。 |
| 取消后重试报同名对象存在 | 工作区 ID、构建序号、取消时间、Terraform 实例、Deployment UID、Pod 与卷事件 | 对照时间线区分镜像拉取、跨节点挂载等待和构建中断。先停止重复提交，保留状态和卷。 |

### 变更边界

- 先核对设备池的管理责任。Volcano 的节点组只约束经过相应调度器和队列的新申请，无法阻止宿主机进程自行用卡。检查无亲和性队列的影响和已有任务的重建路径。移交前确认旧任务退出，禁止为腾卡中断用户作业。
- 判断孤立对象要同时确认构建已结束、状态未跟踪、无活跃用户连接和计算进程、资源及卷归属明确。核对持久卷回收策略，备份配置及需保留的可写层。仅在明确授权下按 UID 和资源版本处理目标。出现冲突先重读，禁止按名称循环删除。不要输出状态文件、令牌或完整环境。
- 对直接创建 Deployment 的模板，核实何时记录资源身份、由谁等待就绪。构建成功后仍要核对 Pod 和 Agent。隔离复现中断时记录重试前后的 UID，另测超时和身份变化，避免误报成功。

### 验收记录

用新建的独立验收工作区和空卷，记录平台、版本、账号、工作区 ID、自动选机参数及各轮 Pod 和 PVC UID。核实可用设备和实际计算，写入测试文件，停止后核对卡申请释放，重启后验证 Agent、计算、原卷和文件摘要。清理仅限本轮获授权的对象，复核原任务及卷。无空卡时单列拒绝测试和无卡启停结果，带卡路径标记阻断。公开面板只展示聚合数字，池外与已绑定可重叠，不能重复扣减。

## Ray 工作区的对象关系

Coder workspace 的 Terraform build 创建 RayCluster；KubeRay Operator 再创建 head 和 worker
Pod。Coder Agent 运行在 head Pod 中，`coder_app` 把 Coder 页面上的 Ray Dashboard 链接代理到
head Pod 内的 `127.0.0.1:8265`。

因此必须区分四个状态：

1. Coder workspace build 状态；
2. RayCluster 自定义资源状态；
3. Ray Pod 和 Ray 节点状态；
4. Coder Agent 与 `coder_app` 健康状态。

## 标准只读检查

```bash
coder list --all
kubectl get rayclusters -A
kubectl get pods -A -l ray.io/cluster -o wide
kubectl describe raycluster -n <namespace> <name>
kubectl logs -n <namespace> <head-pod> -c coder-agent --tail=200
kubectl exec -n <namespace> <head-pod> -c ray-head -- ray status
kubectl exec -n <namespace> <head-pod> -c ray-head -- \
  curl -fsS http://127.0.0.1:8265/api/version
```

Coder CLI 必须使用持有会话的系统用户。用 root 直接运行可能返回空列表而不是权限错误；按照
平台仓库 `tests/t06_coder.sh` 的 `CODER_RUN_AS`、`CODER_HOME` 和 `CODER_URL` 固定身份。

## Ray Dashboard 链接缺失

依次判断：

1. 模板是否声明 `coder_app`，URL 是否为 `http://127.0.0.1:8265`；
2. Dashboard API 在 head Pod 内是否返回 200；
3. Coder Agent 日志是否出现 `workspace app healthy`；
4. 如果没有，检查 Agent 是否成功下载并连接 Coder；
5. 检查 `CODER_AGENT_URL`、Pod DNS 解析、私网监听和 TLS 主机名。

只有 Coder Agent 连上后，Coder 页面才会展示应用链接。Ray Dashboard API 正常但链接缺失时，
不要重启 Ray；先修 Agent 回连路径。

## Ray 作业日志

实验、引擎和控制器应使用 Ray Job，并使用可读的 submission id。取证至少保存：

```bash
ray job list --address=http://127.0.0.1:8265
ray job logs --address=http://127.0.0.1:8265 <submission-id>
find /tmp/ray/session_latest/logs -maxdepth 1 -name 'job-driver-*.log'
```

停止 Devbox 前先把应用结果目录和 Ray job-driver 日志拉走并生成校验清单。正在写入的日志不能
当作最终归档；先停止实验作业，确认日志静止，再归档，最后停止 workspace。

## 停止 Ray Devbox

1. 列出 Ray Jobs，确认没有需要继续运行的实验；
2. 保存结果、Ray 日志和作业状态；
3. 通过 Coder stop 停止 workspace；
4. 等待页面显示 Stopped；
5. 确认 RayCluster 和所有 Ray Pod 消失；
6. 确认 `npu-smi` 中不再有该工作区进程；
7. 确认持久化目录或 PersistentVolumeClaim 仍存在。

不要把“页面显示 Stopped”当作完成。Coder state 已停止、Deployment 仍运行的孤儿必须由
`npc-reconcile` 和现场资源清单发现。
