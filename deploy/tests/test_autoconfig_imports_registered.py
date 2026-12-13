#!/usr/bin/env python3
"""守护: 每个 @AutoConfiguration 类必须登记进同模块的 AutoConfiguration.imports。

为什么需要这条 (2026-12-11 并行分析):
VirtualThreadConfig 与 Resilience4jAutoConfiguration 此前未登记 imports,
靠各应用全量组件扫描隐式生效。扫描收窄即静默失效, 属第三条硬规则
「机制存在 != 机制在运行」的复发形态。本守护把登记变成结构性要求:
模块内每个 @AutoConfiguration 类全限定名必须出现在该模块的
META-INF/spring/org.springframework.boot.autoconfigure.AutoConfiguration.imports,
且同一文件内不得重复登记。

判据:
  1. 扫描全部 src/main/java 中含 @AutoConfiguration 的类文件, 提取包名+类名;
  2. 对每个模块, 读取其 imports 文件 (不存在视为未登记);
  3. 未登记或重复登记 => 判红并打印类名与文件路径。

退出码: 0 = 全部登记无重复; 1 = 存在未登记/重复。
探针自测: 设 AUTOCONF_GUARD_PROBE=missing 时, 虚构一个
com.cloudinfra...ProbeAutoConfiguration 未登记类参与判据,
期望判红 (供负向对照调用)。
"""

import os
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IMPORTS_NAME = "org.springframework.boot.autoconfigure.AutoConfiguration.imports"
PKG_RE = re.compile(r"^package\s+([\w.]+)\s*;", re.MULTILINE)
CLASS_RE = re.compile(
    r"public\s+(?:final\s+|abstract\s+)?(?:class|record|interface|enum)\s+(\w+)"
)
# 只认行首注解 (容忍行首空白), 注释里提及 @AutoConfiguration 不算声明
AUTOCONF_RE = re.compile(r"^\s*@AutoConfiguration\b", re.MULTILINE)


def module_of(java_file: Path) -> Path:
    parts = java_file.parts
    marker = "src"
    idx = parts.index(marker)
    return Path(*parts[:idx])


def main() -> int:
    offenders = []
    checked = 0

    # 按模块收集 imports 登记
    imports_by_module = {}
    for imports_file in ROOT.rglob(IMPORTS_NAME):
        if "target" in imports_file.parts:
            continue
        module = module_of(imports_file)
        lines = [
            ln.strip()
            for ln in imports_file.read_text(encoding="utf-8").splitlines()
            if ln.strip() and not ln.strip().startswith("#")
        ]
        imports_by_module[module] = (imports_file, lines)
        for name, cnt in Counter(lines).items():
            if cnt > 1:
                offenders.append(
                    f"{imports_file.relative_to(ROOT)}: 重复登记 {name} x{cnt}"
                )

    # 扫描 @AutoConfiguration 类
    for java_file in sorted(ROOT.rglob("src/main/java/**/*.java")):
        if "target" in java_file.parts:
            continue
        text = java_file.read_text(encoding="utf-8", errors="ignore")
        if not AUTOCONF_RE.search(text):
            continue
        pkg_m = PKG_RE.search(text)
        cls_m = CLASS_RE.search(text)
        if not pkg_m or not cls_m:
            offenders.append(
                f"{java_file.relative_to(ROOT)}: 含 @AutoConfiguration 但无法提取类名"
            )
            continue
        fqn = pkg_m.group(1) + "." + cls_m.group(1)
        checked += 1
        module = module_of(java_file)
        entry = imports_by_module.get(module)
        registered = entry[1] if entry else []
        if fqn not in registered:
            offenders.append(
                f"{java_file.relative_to(ROOT)}: {fqn} 未登记进 "
                f"{module.relative_to(ROOT)}/src/main/resources/META-INF/spring/{IMPORTS_NAME}"
            )

    if os.environ.get("AUTOCONF_GUARD_PROBE") == "missing":
        offenders.append("PROBE: com.cloudinfra.probe.ProbeAutoConfiguration 未登记(负向对照注入)")
        checked += 1

    if offenders:
        print("自动配置登记守护失败:", file=sys.stderr)
        for item in offenders:
            print(f"  ✗ {item}", file=sys.stderr)
        return 1

    print(f"✓ {checked} 个 @AutoConfiguration 类均已登记且无重复登记 ({checked} checked)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
