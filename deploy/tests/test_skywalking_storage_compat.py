#!/usr/bin/env python3
"""守护: SkyWalking OAP 存储必须为 postgresql, 与本仓 ES 9.0.3 不兼容 elasticsearch。

依据 (仓内实证, 非推测):
  * deploy/compose.yaml skywalking-oap 段注释 (2026-10-03 实测):
    OAP 10.1.0 + ES 9.0.3 -> UnsupportedOperationException:
    Unsupported version: ElasticSearch 9.0; 官方文档明确仅支持 ES 7 and 8。
  * 本仓 ES 服务端为 9.0.3 (为对齐 Spring Boot 4.1 客户端, 见
    test_es_version_alignment.py), 故 OAP 不能共用该 ES 实例。
  * skywalking 库已由 deploy/postgres-init/01-create-skywalking-db.sql
    预建 (2026-10-04), compose postgres 服务挂载该目录。

负向对照: 把 selector 默认改回 elasticsearch (或 compose SW_STORAGE 改回)
-> 必须判红。
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
COMPOSE = ROOT / "deploy/compose.yaml"
APP_YML = ROOT / "deploy/skywalking/config/application.yml"
BASIS = ("依据: SkyWalking 10.1.0 官方仅支持 ElasticSearch 7 and 8, 本仓 ES 9.0.3 "
         "实测抛 Unsupported version: ElasticSearch 9.0 (compose.yaml skywalking-oap "
         "段 2026-10-03 实测注释); ES 9 是为对齐 Spring Boot 4.1 客户端所必需。")


def _env_dict(items) -> dict:
    out = {}
    if isinstance(items, dict):
        return {str(k): str(v) for k, v in items.items()}
    for it in items or []:
        s = str(it)
        if "=" in s:
            k, v = s.split("=", 1)
            out[k] = v
    return out


def main() -> int:
    failures: list[str] = []

    try:
        import yaml
    except ImportError:
        print("FAIL 守护自身失效: 未安装 pyyaml, 无法结构化解析")
        return 1

    compose = yaml.safe_load(COMPOSE.read_text(encoding="utf-8"))
    services = compose.get("services", {})
    oap = services.get("skywalking-oap")
    if not oap:
        print("FAIL compose.yaml 缺 skywalking-oap 服务 —— 扫描结构已变, 不能判绿")
        return 1
    if "postgres" not in services:
        print("FAIL compose.yaml 缺 postgres 服务 —— 扫描结构已变, 不能判绿")
        return 1

    env = _env_dict(oap.get("environment"))

    # (a) compose SW_STORAGE=postgresql 且与 application.yml selector 默认一致
    compose_storage = env.get("SW_STORAGE", "")
    app_text = APP_YML.read_text(encoding="utf-8")
    app = yaml.safe_load(app_text)
    selector_raw = str(app.get("storage", {}).get("selector", ""))
    m = re.fullmatch(r"\$\{SW_STORAGE:([^}]+)\}", selector_raw.strip())
    selector_default = m.group(1) if m else ""
    if not m:
        failures.append(f"application.yml storage.selector 无法解析为 ${{SW_STORAGE:默认}} 形式: {selector_raw!r}")

    # (c) 单向性: selector 为 elasticsearch 直接判红
    if selector_default == "elasticsearch" or compose_storage == "elasticsearch":
        failures.append(
            f"OAP 存储指向 elasticsearch (compose SW_STORAGE={compose_storage!r}, "
            f"selector 默认={selector_default!r}) —— ES 9.0.3 与 SkyWalking 10.1.0 不兼容。{BASIS}")
    if compose_storage != "postgresql":
        failures.append(f"compose skywalking-oap SW_STORAGE={compose_storage!r}, 期望 'postgresql'。{BASIS}")
    elif selector_default != "postgresql":
        failures.append(f"application.yml selector 默认={selector_default!r}, 与 compose SW_STORAGE=postgresql 不一致。{BASIS}")

    # (b) 依赖 postgres 而非 elasticsearch
    deps = oap.get("depends_on") or {}
    dep_names = set(deps.keys()) if isinstance(deps, dict) else {str(d).split(":")[0] for d in deps}
    if "postgres" not in dep_names:
        failures.append(f"skywalking-oap depends_on={sorted(dep_names)}, 缺 postgres:{' service_healthy'}。{BASIS}")
    if "elasticsearch" in dep_names:
        failures.append(f"skywalking-oap 仍 depends_on elasticsearch, 但存储已切 PostgreSQL。{BASIS}")
    if isinstance(deps, dict) and isinstance(deps.get("postgres"), dict):
        cond = deps["postgres"].get("condition", "")
        if cond != "service_healthy":
            failures.append(f"skywalking-oap -> postgres condition={cond!r}, 期望 'service_healthy'")

    # 不得残留 ES 节点变量 (切 PG 后无意义且会误导)
    if "SW_STORAGE_ES_CLUSTER_NODES" in env:
        failures.append("skywalking-oap 仍设置 SW_STORAGE_ES_CLUSTER_NODES, 与 postgresql 存储矛盾")

    # JDBC 指向预建库
    jdbc = env.get("SW_JDBC_URL", "")
    if jdbc != "jdbc:postgresql://cloud-postgres:5432/skywalking":
        failures.append(f"SW_JDBC_URL={jdbc!r}, 期望 jdbc:postgresql://cloud-postgres:5432/skywalking")

    # (d) 密码强占位透传: compose 侧 ${POSTGRES_PASSWORD:?} 且 application.yml 侧 ${SW_DATA_SOURCE_PASSWORD:?}
    pwd = env.get("SW_DATA_SOURCE_PASSWORD", "")
    if not re.match(r"^\$\{POSTGRES_PASSWORD:\?", pwd):
        failures.append(f"SW_DATA_SOURCE_PASSWORD={pwd!r} 不是 ${{POSTGRES_PASSWORD:?}} 强占位透传, 缺失时不得静默兜底")
    user = env.get("SW_DATA_SOURCE_USER", "")
    if not user.startswith("${POSTGRES_USER"):
        failures.append(f"SW_DATA_SOURCE_USER={user!r} 不是 ${{POSTGRES_USER...}} 透传")

    pg_props = (app.get("storage", {}).get("postgresql", {}) or {}).get("properties", {}) or {}
    pg_pwd = str(pg_props.get("dataSource.password", ""))
    if pg_pwd.strip() != "${SW_DATA_SOURCE_PASSWORD:?}":
        failures.append(f"application.yml postgresql dataSource.password={pg_pwd!r}, 期望 ${{SW_DATA_SOURCE_PASSWORD:?}} 强占位")

    if failures:
        print("FAIL SkyWalking OAP 存储兼容守护:")
        for f in failures:
            print(f"  - {f}")
        return 1
    print("PASS SkyWalking OAP 存储兼容: compose SW_STORAGE=postgresql 与 selector 默认一致, "
          "depends_on postgres service_healthy, SW_DATA_SOURCE_PASSWORD 以 :? 强占位透传")
    return 0


if __name__ == "__main__":
    sys.exit(main())
