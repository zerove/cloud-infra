#!/usr/bin/env python3
"""守护: Benchmark 门禁只能由含 ``benchmark`` 标签的合并请求触发。

## 背景（事项38, 2026-12-10 实测, 非推测）

合并请求 #161 仅升级 maven-compiler-plugin 3.13.0→3.16.0, 必跑门禁
（单测集成、质量门禁、端到端验证、原生构建）全部通过, 但
Benchmark Performance Gate 连续 4 次以就绪超时判红 (启动 90997ms, 就绪 false)。
该合并请求标签仅 ``dependencies, maven``, **无 ``benchmark`` 标签**。

## 根因

作业条件曾写为:

    if: contains(github.event.pull_request.labels.*.name, 'benchmark') || github.event.action == 'labeled'

后半个裸条件使**任何标签事件**都运行门禁（含 Dependabot 自动打的
``dependencies`` 标签）。门禁运行时在无 Redis 的 runner 上拉起网关并以
``/management/health`` 就绪检查判定，必然 90 秒超时失败。

## 判据（结构性证据）

1. 触发类型必须含 ``labeled``（否则无标签合并请求后续加标签无法触发）
   且含 ``opened`` / ``synchronize``（带标签新建/更新也应运行）。
2. 作业 ``if`` 条件必须精确等值于
   ``contains(github.event.pull_request.labels.*.name, 'benchmark')``——
   只认标签名 ``benchmark``, 不得含裸 ``github.event.action == 'labeled'``
   旁路, 也不得用 ``contains`` 对**整串**标签文本做子串匹配
   （例如 ``contains(join(...labels...), 'mark')`` 会误认其它标签）。
3. 探针对象从被测文件提取 ``if`` 行, 不在守护里硬编码一份期望文本
   再与自身比较（AGENTS.md 第五课: 探针自证会假绿）; 期望值是**标签名**
   这一语义, 不是整行文本的回声。

## 负向对照

把 .github/workflows/benchmark-gate.yml 的 ``if`` 改回含裸
``github.event.action == 'labeled'`` 后, 本脚本必须退出码 1。
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
WORKFLOW = REPO / ".github" / "workflows" / "benchmark-gate.yml"

EXPECTED_LABEL_EXPR = "contains(github.event.pull_request.labels.*.name, 'benchmark')"


def _job_if_condition(text: str) -> str | None:
    """取出 benchmark-gate 作业的 ``if`` 条件值（剥离行尾注释）。"""
    for line in text.splitlines():
        stripped = line.strip()
        m = re.match(r"if:\s*(.+)$", stripped)
        if m:
            value = m.group(1).strip()
            # 剥离行尾 YAML 注释（# 前有空格）
            value = re.sub(r"\s+#.*$", "", value).strip()
            return value
    return None


def _trigger_types(text: str) -> list[str]:
    m = re.search(r"types:\s*\[([^\]]*)\]", text)
    if not m:
        return []
    return [t.strip() for t in m.group(1).split(",") if t.strip()]


def main() -> int:
    if not WORKFLOW.is_file():
        print(f"FAIL: 工作流文件不存在: {WORKFLOW}")
        return 1
    text = WORKFLOW.read_text(encoding="utf-8")
    failures: list[str] = []

    types = _trigger_types(text)
    for required in ("opened", "synchronize", "labeled"):
        if required not in types:
            failures.append(f"触发类型缺少 {required!r}（当前: {types}）")

    cond = _job_if_condition(text)
    if cond is None:
        failures.append("未找到作业级 if 条件（门禁将无条件运行）")
    else:
        if cond != EXPECTED_LABEL_EXPR:
            failures.append(
                f"作业 if 条件必须是精确标签名匹配 {EXPECTED_LABEL_EXPR!r}，实际: {cond!r}"
            )
        if "github.event.action ==" in cond:
            failures.append(
                "条件含裸 github.event.action == 旁路：任何标签事件都会误触发"
                "（事项38 根因），必须删除"
            )
        m = re.search(r"contains\(\s*([^,]+),\s*'([^']+)'\s*\)", cond)
        if not m:
            failures.append("条件中找不到 contains(标签列表, '标签名') 形式")
        elif m.group(2) != "benchmark":
            failures.append(f"触发标签名必须是 'benchmark'，实际: {m.group(2)!r}")
        elif "labels.*.name" not in m.group(1):
            failures.append(
                "contains 的第一参数必须枚举标签名 (labels.*.name)，"
                f"实际: {m.group(1).strip()!r}（对整串做子串匹配会误认）"
            )

    if failures:
        print("FAIL: 基准门禁触发条件守护未通过:")
        for f in failures:
            print(f"  - {f}")
        return 1
    print("PASS: 基准门禁仅由含 'benchmark' 标签的合并请求触发（事项38 守护）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
