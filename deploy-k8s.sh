#!/bin/bash
# 按环境部署 cloud-infra 到 Kubernetes (Helm 面)。
#
# 2026-10-17: 原实现走 kustomize (manifests/overlays/$ENV), 该目录已删除 ——
# 仓库现以 deploy/k8s/<service>/ 为唯一 K8s 部署面, 环境差异由
# deploy/environments/<env>/values-*.yaml 承载。
set -euo pipefail

ENV=${1:-dev}
ROOT="$(cd "$(dirname "$0")" && pwd)"
CHART_ROOT="$ROOT/deploy/k8s"
ENV_VALUES="$ROOT/deploy/environments/$ENV"
NAMESPACE="cloud-infra"

if [ ! -d "$ENV_VALUES" ]; then
    echo "错误: 指定的环境不存在: $ENV_VALUES (可选: dev|staging|prod)" >&2
    exit 1
fi

# 密钥 values 改名回落 (三级, 2026-12-13):
# 1) 真实文件 values-secrets.yaml 优先 —— 该文件不入库, 供运维本地放置真实值;
# 2) 缺失时回落已入库模板 values-secrets.example.yaml 并显式告警 —— 模板敏感键为空
#    模板形态, 回落只保证 Helm values 结构完整, 真实密钥仍须经 SealedSecret/Vault/
#    环境变量注入, 禁止把真实值写回模板或期望告警文件带真实值;
# 3) 两者皆无则失败退出, 不静默缺文件部署。
SECRETS_VALUES="$ENV_VALUES/values-secrets.yaml"
if [ ! -f "$SECRETS_VALUES" ]; then
    if [ -f "$ENV_VALUES/values-secrets.example.yaml" ]; then
        echo "警告: $ENV 的真实密钥文件 values-secrets.yaml 不存在, 回落模板 values-secrets.example.yaml (敏感值为空模板形态; 真实密钥须经 SealedSecret/Vault/环境变量注入)" >&2
        SECRETS_VALUES="$ENV_VALUES/values-secrets.example.yaml"
    else
        echo "错误: $ENV 既无真实密钥文件 $ENV_VALUES/values-secrets.yaml, 也无模板 $ENV_VALUES/values-secrets.example.yaml, 终止部署" >&2
        exit 1
    fi
fi

# 基础设施先行, 再业务服务 —— 与原 kustomize 的分层意图一致
TIER_INFRA=(infra)
TIER_APP=(auth gateway system file notification search)

deploy_chart() {
    local name=$1
    local values_file="${2:-}"
    if [ ! -d "$CHART_ROOT/$name" ]; then
        echo "跳过 $name: $CHART_ROOT/$name 不存在"
        return 0
    fi
    echo ">>> 安装 $name ($ENV)"
    helm upgrade --install "$name" "$CHART_ROOT/$name" \
        --namespace "$NAMESPACE" --create-namespace \
        -f "$ENV_VALUES/values-common.yaml" \
        -f "$SECRETS_VALUES" \
        ${values_file:+-f "$ENV_VALUES/values-$values_file.yaml"} \
        --wait --timeout 10m --atomic
}

for name in "${TIER_INFRA[@]}"; do deploy_chart "$name"; done
for name in "${TIER_APP[@]}"; do deploy_chart "$name" "$name"; done

echo ">>> 等待业务服务就绪..."
kubectl wait --namespace "$NAMESPACE" \
    --for=condition=ready pod \
    -l "app.kubernetes.io/part-of=cloud-infra" --timeout=300s

echo ">>> $ENV 环境部署完成。"
kubectl get pods --namespace "$NAMESPACE"