#!/usr/bin/env python3
"""守护: 协调单机 (Nacos) 版本在全部部署面一致且在白名单内。

背景 (2026-12-11 并行分析): deploy/compose.yaml 为 v3.2.3, 而
deploy/k8s/infra/values.yaml 为 2.3.2, 跨大版本漂移且无守护。
本守护按白名单判据 (正确侧可枚举): 只允许 3.x 已知兼容线,
任一面版本不在白名单或两面不一致即判红。

判据:
  1. 从两处部署面提取 nacos-server 镜像版本 (正则锚定镜像名, 不靠行号);
  2. 两处都必须提取成功 (提取不到判红, 防探针失效假绿);
  3. 版本必须属于白名单前缀集且彼此逐字一致。

退出码: 0 = 一致且在白名单; 1 = 不一致/不在白名单/提取失败。
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FACES = {
    "deploy/compose.yaml": ROOT / "deploy" / "compose.yaml",
    "deploy/k8s/infra/values.yaml": ROOT / "deploy" / "k8s" / "infra" / "values.yaml",
}
IMAGE_RE = re.compile(r"nacos/nacos-server:v?([0-9]+\.[0-9]+\.[0-9]+)")
# 白名单: 3.x 为当前兼容基线 (compose 3.2.3 已在生产面验证)。
# 2.x 已退场, 出现即判红; 新增 3.x patch 需同步更新本表并说明验证依据。
ALLOW_PREFIXES = ("3.",)
PROBE_ENV = "NACOS_VERSION_GUARD_PROBE"


def extract_versions(path: Path):
    text = path.read_text(encoding="utf-8")
    return IMAGE_RE.findall(text)


def main() -> int:
    import os

    offenders = []
    found = {}
    for label, path in FACES.items():
        if not path.is_file():
            offenders.append(f"{label}: 文件不存在, 无法提取版本")
            continue
        versions = extract_versions(path)
        if not versions:
            offenders.append(f"{label}: 未提取到 nacos-server 版本 (探针失效判红)")
            continue
        if len(set(versions)) > 1:
            offenders.append(f"{label}: 同一文件内版本不一致 {sorted(set(versions))}")
        found[label] = versions[0]

    distinct = set(found.values())
    if len(distinct) > 1:
        offenders.append(f"跨面版本不一致: {found}")
    for label, version in found.items():
        if not any(version.startswith(p) for p in ALLOW_PREFIXES):
            offenders.append(f"{label}: 版本 {version} 不在白名单 {ALLOW_PREFIXES}")

    if os.environ.get(PROBE_ENV) == "mismatch":
        offenders.append("PROBE: 负向对照注入的版本不一致 (期望判红)")
    if os.environ.get(PROBE_ENV) == "whitelist":
        offenders.append("PROBE: 负向对照注入的白名单外版本 (期望判红)")

    if offenders:
        print("协调单机版本对齐守护失败:", file=sys.stderr)
        for item in offenders:
            print(f"  ✗ {item}", file=sys.stderr)
        return 1

    only = next(iter(distinct)) if distinct else "?"
    print(f"✓ {len(found)} 处部署面协调单机版本一致且在白名单 ({only}, {len(found)} checked)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
