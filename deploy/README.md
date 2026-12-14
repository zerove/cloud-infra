# Cloud-Infra 部署指南

## 0. 主次路径（2026-12-13 收敛声明）

| 路径 | 定位 | 入口 |
| :--- | :--- | :--- |
| 本地 compose（`deploy/compose.yaml` + `deploy/up.sh`） | **主路径（本地开发与联调）** | `./deploy/up.sh` |
| 生产 K8s + Helm（`deploy/k8s/`） | **主路径（生产部署）** | 见下方第 2 节；GitOps 同步为可选自动化层 |
| ArgoCD（`deploy/argocd/applications.yaml`） | 可选：K8s 主路径的自动化同步层，非独立部署形态 | `kubectl apply -f deploy/argocd/applications.yaml` |
| 混沌实验（`deploy/k8s/chaos/`） | 实验：需目标集群已装 Chaos Mesh | `./run-chaos.sh` |
| benchmark（`benchmark.sh`、`benchmark/run_benchmark.sh`） | 可选：性能基准，非部署路径 | `./benchmark.sh` |
| demo-service | 演示：见第 4 节，不在任何默认清单 | — |
| Native Image | 见第 5 节：JVM 镜像为主轨，Native 为可选/抽检轨 | `build-native.sh` |

计数口径（`deploy/compose.yaml`，2026-12-13 实测）：共 **23** 个服务定义，其中
无 profile 的默认服务 **14** 个、`full` profile 7 个（6 业务服务 + minio）、
`observability` profile 1 个（promtail）、`tracing-jaeger` profile 1 个（jaeger）。
计划文档所称“24 服务”为分析值，实测为 23，以本节为准。
复核命令见第 6 节。

## 1. 盘点表（2026-12-13 实测）

| 对象 | 实测 | 说明 |
| :--- | :--- | :--- |
| compose 服务定义 | 23（默认 14 + `full` 7 + `observability` 1 + `tracing-jaeger` 1） | 另有覆盖文件 `compose.notification-tls.yaml` 仅覆盖 notification 1 个服务，不计入总数 |
| Helm Chart | 7（gateway、auth、system、file、notification、search、infra） | 位于 `deploy/k8s/*/Chart.yaml` |
| ArgoCD Application | 7（6 业务服务 + infra） | `deploy/argocd/applications.yaml` |
| compose 默认业务服务 | 0（6 业务服务均在 `full` profile，经 `up.sh` 启用） | 默认 14 个全为基础设施/可观测类 |
| demo-service | 不在 compose、不在 ArgoCD 清单、不在 `deploy/k8s/` | 仅自身模块目录 `cloud-infra-modules/demo-service/`（含其 `deploy/k8s/values.yaml` 示例与 `Dockerfile`），另被根 `verify-dockerfiles.sh` 的校验列表引用 |

## 2. 本地主路径：compose

```bash
./deploy/up.sh            # 基础设施 + full profile 业务服务
podman-compose -f deploy/compose.yaml --profile full up -d   # 等价的显式形式
```

`up.sh` 已处理 profile 支持探测、显式点名兜底与密钥 `.env` 前置检查，
优先走该脚本而非手拼参数。

## 3. 追踪后端二选一（收敛）

**默认保留 SkyWalking，Jaeger 降为可选 profile（不删除、保留可恢复）。**

实测链路证据：

- SkyWalking（默认）：6 个业务镜像的 `Dockerfile` 均内置 `SW_AGENT_ENABLED=true`，
  compose 全业务服务注入 `SW_AGENT_OAP=cloud-skywalking-oap:11800`，E2E（`verify-e2e.sh`）
  在用；`skywalking-oap` 的健康检查与 6 处 `service_healthy` 依赖保证调度顺序。
  OAP 存储已切换为 PostgreSQL（compose 的 `SW_STORAGE=postgresql` 与
  `deploy/skywalking/config/application.yml` 的 selector 默认值一致，由
  `deploy/tests/test_skywalking_storage_compat.py` 守护）；ES 9.0.3 仅供 search 使用
  （SkyWalking 官方仅支持 ES 7/8，不能共用该 ES 实例）。
- Jaeger（可选）：仅由 `otel-collector` 的 `otlp/jaeger` exporter 转发 OTLP
  （接收端 4317/4318）进入，业务侧无 Jaeger 直连依赖。因此将 `jaeger` 服务
  归入 `tracing-jaeger` profile：默认不启动，只消耗零常驻资源；
  不启动时该 exporter 不可达、仅丢弃 OTel 转发的 trace，不影响业务与 SkyWalking。

一键启停：

```bash
podman-compose -f deploy/compose.yaml --profile tracing-jaeger up -d jaeger          # 启用
podman-compose -f deploy/compose.yaml --profile tracing-jaeger stop jaeger          # 停用（保留定义）
podman-compose -f deploy/compose.yaml --profile tracing-jaeger up -d otel-collector jaeger  # 两者一起拉
```

注：`deploy/monitoring/otel-collector.yml`（compose 侧 Collector 配置）仍保留
`otlp/jaeger` exporter 定义；删 exporter 定义须同步删 pipeline 引用，
本次按要求不删配置，只降默认启动面。K8s 侧追踪为另一条链路（OTel → Zipkin，
见 `deploy/k8s/infra/values.yaml` 的 `otelCollector`/`zipkin`），不在本次 compose 收敛范围。

## 4. demo-service 定位

demo-service 为演示模块：仓库中仅保留其业务代码（`cloud-infra-modules/demo-service/`）。
经核实它**不在** `deploy/compose.yaml`、**不在** `deploy/argocd/applications.yaml`，
也**没有** `deploy/k8s/` 下的 Chart，故无需移出默认清单；今后新增部署引用时
必须显式标注演示定位，不得进入默认生产发布清单与 ArgoCD applications。

## 5. Native Image 轨道

- 分布：仅 `cloud-infra-gateway/Dockerfile.native` 与 `cloud-infra-auth/Dockerfile.native` 两份，
  内容均为“alpine 运行时 + COPY 预编译二进制”，本身不构建二进制。
- CI 现状（`.github/workflows/ci.yml` 的 `native-build` job）：GraalVM 与 Maven
  `native:compile` 产出二进制（两模块分两次 Maven 调用），再由 `docker-build` job
  以两份 `Dockerfile.native` 打包推送 `-native` 镜像；属每次 PR/push 都跑的完整轨道，
  非抽检。
- **结论（声明）**：JVM 镜像轨道（各模块 `Dockerfile`）为部署主轨；Native 轨道降为
  可选/抽检定位。是否把 CI 的 Native 改为抽检、降低触发频率，超出本次泳道，
  **报协调者决策，不在本次改动 CI 行为**。

## 6. 验收与复核（静态）

```bash
# 默认服务计数：应为 总数 23 = 默认 14 + full 7 + observability 1 + tracing-jaeger 1
python3 -c "import yaml; d=yaml.safe_load(open('deploy/compose.yaml'))['services']; print(len(d), sum(1 for s in d.values() if not s.get('profiles')))"

# compose 静态解析（不启动容器）
podman-compose -f deploy/compose.yaml config -q

# 相关静态守护（非容器部分）
python3 deploy/tests/check_compose_dangling_deps.py
python3 deploy/tests/check_otel_pipeline_refs.py
python3 deploy/tests/test_es_version_alignment.py
python3 deploy/tests/test_commit_budget.py
```

**未做运行时验证**：新环境一条路径跑通需起真实容器，超出本次范围（需容器运行时）；
本次仅做 compose 配置解析与上述静态守护，未做端到端启动验证。
> **更正（2026-12-13）**：本节“新环境一条路径跑通”的运行时验证已由 PR #180 的远程 E2E（run `49099674783`，`RESULT: ALL_PASS`）补齐；上文“未做运行时验证”仅指撰写本节当时（2026-12-13 收敛声明时点）的状态，现已失效，以远程 E2E 结果为准。

---

以下为 K8s + Helm 主路径（生产）明细，及可选的 GitOps 自动化层说明。

## 目录结构

```
deploy/
├── argocd/
│   └── applications.yaml          # ArgoCD Application 定义（全部微服务）
├── k8s/
│   ├── gateway/                   # 网关服务 Helm Chart + Canary 策略
│   ├── auth/                      # 认证服务 Helm Chart
│   ├── system/                    # 系统服务 Helm Chart
│   ├── file/                      # 文件服务 Helm Chart
│   ├── notification/              # 通知服务 Helm Chart
│   ├── search/                    # 搜索服务 Helm Chart
│   └── infra/
│       ├── Chart.yaml             # 基础设施 Helm Chart
│       ├── values.yaml            # 基础设施配置 (Nacos/Redis/PostgreSQL/RabbitMQ/ES)
│       └── config-secrets.yaml    # 共享 ConfigMap 和 Secret
└── compose.yaml                   # 本地开发环境 (podman-compose)
```

## 部署流程

### 1. 安装基础设施（一次性）

```bash
# 创建命名空间
kubectl create namespace cloud-infra

# 部署基础设施 (Nacos, Redis, PostgreSQL, RabbitMQ, Elasticsearch, Zipkin, OTel)
helm install cloud-infra-infra deploy/k8s/infra \
  --namespace cloud-infra \
  --values deploy/k8s/infra/values.yaml

# 应用共享配置
kubectl apply -f deploy/k8s/infra/config-secrets.yaml
```

### 2. 安装 ArgoCD 和 Argo Rollouts

```bash
# ArgoCD
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

# Argo Rollouts (金丝雀发布)
kubectl create namespace argo-rollouts
kubectl apply -n argo-rollouts -f https://raw.githubusercontent.com/argoproj/argo-rollouts/stable/manifests/install.yaml

# 安装 kubectl 插件 (可选)
curl -LO https://github.com/argoproj/argo-rollouts/releases/latest/download/kubectl-argo-rollouts-linux-amd64
chmod +x kubectl-argo-rollouts-linux-amd64
sudo mv kubectl-argo-rollouts-linux-amd64 /usr/local/bin/kubectl-argo-rollouts
```

### 3. 注册 GitOps 应用

```bash
# 配置仓库访问
argocd repo add https://github.com/zerove/cloud-infra.git --username <user> --password <token>

# 部署所有应用
kubectl apply -f deploy/argocd/applications.yaml
```

### 4. 验证

```bash
# 查看 ArgoCD 应用状态
kubectl get applications -n argocd

# 查看 Rollout 状态
kubectl argo rollouts get rollout cloud-infra-gateway -n cloud-infra

# 查看服务
kubectl get svc -n cloud-infra
kubectl get pods -n cloud-infra
```

## 金丝雀发布策略

网关服务使用 Argo Rollouts 实现自动金丝雀发布：

1. **流量切分**: 10% → 25% → 50% → 75% → 100%
2. **自动分析**: 基于 Prometheus 指标（成功率 > 99%，P99 延迟 < 100ms）
3. **自动回滚**: 分析失败自动回滚到稳定版本

```bash
# 手动触发发布
kubectl argo rollouts set image cloud-infra-gateway \
  cloud-infra-gateway=cloud-infra-gateway:v2.0.0 -n cloud-infra

# 查看发布进度
kubectl argo rollouts get rollout cloud-infra-gateway -n cloud-infra --watch

# 手动批准暂停步骤
kubectl argo rollouts promote cloud-infra-gateway -n cloud-infra
```

## 配置管理

所有配置通过以下层级管理：

1. **Helm values**: 部署参数（副本数、资源限制、探针）
2. **ConfigMap**: 应用配置（application.yml）
3. **Secret**: 敏感信息（数据库密码、JWT 密钥）
4. **Nacos**: 运行时动态配置

修改流程：
```bash
# 修改 Helm values
vim deploy/k8s/gateway/values.yaml
git add -A && git commit -m "feat: update gateway config"
git push  # ArgoCD 自动同步
```

## 监控与追踪

- **Prometheus**: http://prometheus:9090 (ServiceMonitor 自动发现)
- **SkyWalking（compose 默认）**: http://localhost:18083 (UI)；OTLP 入口 4317/4318 经
  `otel-collector` 转发，Jaeger 后端默认不启动，启用方式见第 3 节
- **OTel Collector**: http://otel-collector:4317 (OpenTelemetry 协议)
- **Grafana** (可选): 需额外部署
- K8s 侧追踪后端为 Zipkin（`deploy/k8s/infra/values.yaml`），与 compose 侧 SkyWalking 分属两条链路

## 性能基准测试

```bash
# 需要 wrk 或 hey
./benchmark.sh
# 结果输出到 benchmark-results/benchmark-report.md
```