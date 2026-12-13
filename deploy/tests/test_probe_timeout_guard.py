#!/usr/bin/env python3
"""守护: 探测型 curl 必须带超时上限, 且失败现场必须能回显。

## 背景（2026-12-13, CI E2E run 49038005369 实证）

job 在 ``verify-e2e.sh [3/7]`` 步调 ``deploy/up.sh --full`` 时挂死 32 分钟,
直至 40 分钟任务超时被取消。挂点不可见的三个原因叠加:

1. ``deploy/up.sh`` 全部 11 处探测 curl **无 ``--max-time``**:
   等待循环本身有界（90 次 × 2 秒）, 但单次无超时请求可无限阻塞,
   服务半死不活时直接吃光任务预算;
2. ``verify-e2e.sh`` 把 ``up.sh`` 输出整段重定向到 ``.e2e-up.log``:
   卡在哪一步在 job 日志里完全看不见（只有重定向前最后一行）;
3. 产物上传步 ``if: failure()`` 在 job 被取消时被跳过,
   ``.e2e-up.log`` 等失败现场全部丢失。

## 三条判据（与上面三个根因一一对应）

| # | 判据 | 为何 |
| :--- | :--- | :--- |
| 1 | ``deploy/up.sh`` 每处 ``curl`` 命令行都含 ``--max-time`` | 无超时 curl 可无限阻塞, 与「循环有界」无关 |
| 2 | ``verify-e2e.sh`` 调 ``up.sh --full`` 用 ``tee`` 双写 + ``PIPESTATUS`` 判真实退出码 | 双写保证取消前卡点已进 job 日志; PIPESTATUS 防止 tee 吞掉真实失败 |
| 3 | ``e2e.yml`` 产物步不只在 ``failure()`` 时执行 | 覆盖取消外的失败路径; 取消场景靠判据 2 保全 |

判据 2/3 的另一半是**负向对照**: 把任一条件改回去本守护必须变红
（用临时副本注入缺陷后重跑检查, 不污染工作树）。

## 为什么 ``--max-time 10`` 而不是更短/更长

与 ``verify-e2e.sh`` 既有探针口径一致（10 秒）。探测目标都在本机
容器网络内, 正常响应远小于 1 秒; 10 秒已是「服务半死不活」与
「冷启动慢」的分界。Nacos 冷启动靠循环次数（90 次）兜底, 不靠单请求时长。
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
UP_SH = os.path.join(ROOT, "deploy", "up.sh")
VERIFY = os.path.join(ROOT, "verify-e2e.sh")
E2E_YML = os.path.join(ROOT, ".github", "workflows", "e2e.yml")


def read(path: str) -> str:
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def check_up_timeouts(text: str) -> list[str]:
    """up.sh 每处 curl 命令行（逻辑行）都必须带 --max-time。"""
    problems: list[str] = []
    # 逻辑行: 把反斜杠续行拼成一行再判, 否则多行 curl 的 --max-time 在续行上抓不到
    logical = re.sub(r"\\\n\s*", " ", text)
    for m in re.finditer(r".*?\bcurl\b.*", logical):
        line = m.group(0)
        # 跳过注释行与提及 curl 的说明文字（本守护自己的 docstring 会写 curl 字样,
        # 但被检文件是 up.sh, 其注释里也有「依赖: podman-compose, curl」——按行首 # 跳过）
        if line.lstrip().startswith("#"):
            continue
        if "curl" in line and "--max-time" not in line:
            problems.append(f"up.sh 无超时 curl: {line.strip()[:100]}")
    return problems


def check_verify_tee(text: str) -> list[str]:
    problems = []
    # 锚定 [3/7] 段落: 全文件 `in` 判断会被文件其他位置的既有
    # ${PIPESTATUS[0]} 用法（约 174 行）放行, 故只在此段内找。
    start = text.find("[3/7] 启动基础设施")
    if start < 0:
        return ["verify-e2e.sh 找不到 [3/7] 启动段落"]
    end = text.find("[4/7]", start)
    if end < 0:
        end = text.find("# 3c.", start)
    seg = text[start:end] if end > start else text[start:]
    logical = re.sub(r"\\\n\s*", " ", seg)
    if not re.search(r"up\.sh\s+--full.*\|\s*tee\b", logical):
        problems.append("verify-e2e.sh [3/7] 未用 tee 双写 up.sh --full 输出")
    if "PIPESTATUS" not in seg:
        problems.append("verify-e2e.sh [3/7] 缺少 PIPESTATUS 真实退出码判定")
    return problems


def check_artifact_condition(text: str) -> list[str]:
    problems = []
    # 上传步条件不能只有 failure(): 取消/成功时同样需要现场（成功便于复盘）
    m = re.search(r"Upload E2E logs on failure.*?if:\s*(.+)", text, re.S)
    if not m:
        problems.append("e2e.yml 找不到产物上传步条件")
        return problems
    # (.+) 在 re.S 下会吞到文件末尾, 只取首行才是 if 的值
    cond = m.group(1).splitlines()[0].strip() if m.group(1).splitlines() else ""
    bare = cond
    for wrapper in ("${{", "}}"):
        bare = bare.replace(wrapper, "")
    bare = bare.strip()
    if bare == "failure()":
        problems.append(f"e2e.yml 产物步条件仍只有 failure(): {cond}")
    elif "failure()" in bare and "!cancelled()" not in bare and "always()" not in bare:
        problems.append(f"e2e.yml 产物步条件缺少取消豁免: {cond}")
    return problems


def run_checks(up_text: str, verify_text: str, yml_text: str) -> list[str]:
    return (
        check_up_timeouts(up_text)
        + check_verify_tee(verify_text)
        + check_artifact_condition(yml_text)
    )


def main() -> int:
    up_text = read(UP_SH)
    verify_text = read(VERIFY)
    yml_text = read(E2E_YML)

    problems = run_checks(up_text, verify_text, yml_text)
    if problems:
        print("FAIL 部署探针超时/现场保全守护未通过:")
        for p in problems:
            print(f"  - {p}")
        return 1
    print("PASS 部署探针超时/现场保全守护通过 (正向)")

    # ---- 负向对照: 注入三类缺陷, 守护逻辑必须判红 ----
    tmp = tempfile.mkdtemp(prefix="probe-timeout-guard-")
    try:
        # 缺陷 1: 抹掉 up.sh 一处 --max-time
        bad_up = up_text.replace("--max-time 10", "", 1)
        # 缺陷 2: tee 改回纯重定向: 把 `| tee "$UP_LOG"` 整段删掉,
        #   同时把 UP_RC=${PIPESTATUS[0]} 改回普通判定。只追加comment
        #   判定仍会命中 tee 模式, 负向对照假绿 —— 必须是真实形态回退。
        bad_verify = verify_text.replace(
            './deploy/up.sh --full 2>&1 | tee "$UP_LOG" || true',
            './deploy/up.sh --full > "$UP_LOG" 2>&1',
        )
        bad_verify = bad_verify.replace("UP_RC=${PIPESTATUS[0]}", "UP_RC=0")
        # 注入自检: 若没改出差异, 负向对照本身失效, 直接报红
        assert bad_verify != verify_text, "缺陷 2 注入未生效"
        seg_bad = bad_verify[bad_verify.find("[3/7] 启动基础设施"):]
        assert "| tee" not in seg_bad[:600], "缺陷 2 段落内仍含 tee, 注入未生效"
        # 缺陷 3: 产物步条件改回 failure()
        bad_yml = re.sub(
            r"if:\s*\$\{\{ !cancelled\(\) \}\}",
            "if: failure()",
            yml_text,
            count=1,
        )
        neg = run_checks(bad_up, bad_verify, bad_yml)
        if len(neg) < 3:
            print(f"FAIL 负向对照只检出 {len(neg)} 项 (预期至少 3): {neg}")
            return 1
        print(f"PASS 负向对照变红 ({len(neg)} 项问题被检出, 符合预期)")

        # 子进程自检: 在临时副本上真跑一遍本脚本的判定函数
        # （防止 run_checks 仅为内存字符串检查、与文件读取路径脱节）
        copies = {
            "deploy": ("up.sh", bad_up),
        }
        for sub, (name, content) in copies.items():
            dest = os.path.join(tmp, sub)
            os.makedirs(dest, exist_ok=True)
            with open(os.path.join(dest, name), "w", encoding="utf-8") as f:
                f.write(content)
        sub = subprocess.run(
            [
                sys.executable,
                "-c",
                "import sys; sys.path.insert(0, %r); "
                "import test_probe_timeout_guard as g; "
                "p = g.check_up_timeouts(open(%r, encoding='utf-8').read()); "
                "sys.exit(1 if p else 0)"
                % (os.path.dirname(os.path.abspath(__file__)), os.path.join(tmp, "deploy", "up.sh")),
            ],
            capture_output=True,
            text=True,
            timeout=60,
        )
        if sub.returncode == 0:
            print("FAIL 子进程负向对照未变红")
            return 1
        print("PASS 子进程负向对照变红 (真实文件路径判定)")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
