#!/usr/bin/env python3
"""守护: 容器内 Spring 占位符必须有透传来源 (2026-12-13)。

背景 (E2E run 49043390540, 40 分钟超时取消):
分支把 deploy/config/*.yaml 与各模块 application.yml 的
弱默认口令改成了 ${VAR:?} 强占位。占位符由 Spring 在容器内解析,
而 podman-compose --env-file 只做 compose 插值, 不注入容器环境;
容器只拿到 compose 里 environment 段显式写出的变量。
未透传的变量解析失败 -> 应用起不来 -> 健康检查永不通过 ->
podman-compose 对 service_healthy 依赖 while True 无限等待 ->
整段 up 无限阻塞, 只能靠任务超时取消。

本守护断言: deploy/config/*.yaml 与各模块 application.yml 中
所有 ${VAR:?} 变量, 必须在对应微服务的 compose environment 段
中以 ${VAR...} 形式出现 (即有透传来源)。

反向同样必须成立 (E2E run 49048609878): 地址变量不得从 .env
透传进容器。.env/.env.example 里的 localhost 地址是给宿主机
直连的; 注入容器会覆盖 deploy/config 的 cloud-* 默认值, 使应用
连到容器自身而 Connection refused。地址变量清单见下
HOST_ADDRESS_VARS, 它们应由 deploy/config 的 cloud-* 默认值提供。
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
COMPOSE = ROOT / "deploy/compose.yaml"
CONFIG_DIR = ROOT / "deploy/config"

MICROSERVICES = ["gateway", "auth", "system", "file", "notification", "search"]

# deploy/config 文件名 -> compose 服务名
CONFIG_TO_SERVICE = {
    "auth.yaml": "auth",
    "file-service.yaml": "file",
    "notification-service.yaml": "notification",
    "search-service.yaml": "search",
    "system-module.yaml": "system",
    "gateway.yaml": "gateway",
}

PLACEHOLDER_RE = re.compile(r"\$\{([A-Z][A-Z0-9_]*):\?\}")

# 有意不在容器 environment 中透传的宿主直连地址变量（见文件头说明）。
HOST_ADDRESS_VARS = {
    "SPRING_DATASOURCE_HOST",
    "SPRING_DATASOURCE_PORT",
    "SPRING_DATA_REDIS_HOST",
    "SPRING_DATA_REDIS_PORT",
    "MINIO_ENDPOINT",
    "NACOS_ADDR",
    "NACOS_HOST",
    "NACOS_PORT",
    "ELASTICSEARCH_URIS",
}


def required_vars(path: Path) -> set[str]:
    if not path.exists():
        return set()
    return set(PLACEHOLDER_RE.findall(path.read_text(encoding="utf-8", errors="ignore")))


def service_block(compose_text: str, service: str) -> str:
    m = re.search(rf"^  {re.escape(service)}:\n", compose_text, re.M)
    if not m:
        return ""
    nxt = re.search(r"^  [a-z][a-z0-9-]*:\n", compose_text[m.end():])
    end = m.end() + nxt.start() if nxt else len(compose_text)
    return compose_text[m.start():end]


def check(compose_text: str, root: Path) -> list[str]:
    import yaml

    try:
        services = yaml.safe_load(compose_text).get("services", {})
    except Exception as exc:  # noqa: BLE001 - 守护脚本的职责就是报告解析失败
        return [f"compose YAML 解析失败: {exc}"]
    problems: list[str] = []
    for service in MICROSERVICES:
        svc = services.get(service)
        if not isinstance(svc, dict):
            problems.append(f"compose 中找不到服务 {service}")
            continue
        env = svc.get("environment") or {}
        env_keys = set(env) if isinstance(env, dict) else {
            str(e).split("=", 1)[0] for e in env
        }
        # 该服务需要的变量: 自己的 deploy/config + 自己的 application.yml
        need: set[str] = set()
        for cfg, svc_name in CONFIG_TO_SERVICE.items():
            if svc_name == service:
                need |= required_vars(root / "deploy/config" / cfg)
        candidates = [
            root / f"cloud-infra-modules/{service}-module/src/main/resources/application.yml",
            root / f"cloud-infra-modules/{service}-service/src/main/resources/application.yml",
            root / f"cloud-infra-{service}/src/main/resources/application.yml",
            root / "cloud-infra-gateway/src/main/resources/application.yml",
        ]
        for c in candidates:
            need |= required_vars(c)
        for var in sorted(need):
            if var not in env_keys:
                problems.append(f"{service}: 必需变量 {var} 未透传到容器环境")
        for var in sorted(HOST_ADDRESS_VARS):
            if var in env_keys:
                problems.append(f"{service}: 宿主地址变量 {var} 不应透传到容器环境")
    return problems


def main() -> int:
    compose_text = COMPOSE.read_text(encoding="utf-8", errors="ignore")
    problems = check(compose_text, ROOT)
    if problems:
        print("FAIL: 容器环境透传不完整:")
        for p in problems:
            print(f"  - {p}")
        return 1
    print("PASS: ${VAR:?} 占位符均有透传来源，且宿主地址变量未注入容器")
    return 0


if __name__ == "__main__":
    sys.exit(main())
