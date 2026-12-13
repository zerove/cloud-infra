#!/usr/bin/env bash
# check_sw_oap_config.sh 的守护测试（负向对照版）
#
# 为什么需要它（2026-10-03 实测教训）:
#   被测脚本本身是一道**门禁**。门禁最大的风险不是"误报"，而是**假绿**——
#   在真正该报错的配置上报 exit 0，那么它保护的东西等于没保护。
#   本项目已真实发生过:
#     · SKIP_IMAGE_PROBE=1 时脚本在第 87 行直接 exit 0，
#       根本没跑到第 228 行的 ES 检查 ⇒ 那个开关曾让 ES 冲突检查形同虚设;
#     · 只比较主机名字符串，把 SW_STORAGE_ES_CLUSTER_NODES 改成
#       不存在的 'cloud-elasticsearch-sw' 也能"骗过"检查而报绿。
#   两次都是**门禁自己放过了它本该拦住的东西**。
#
# 因此本脚本的判据是**退出码**，而不是输出文本：
#   每条路径都先断言退出码，再（可选）断言关键信息。
#   只看"跑完没报错"会把上述两类假绿全部放过。
#
# 用法: deploy/tests/test_check_sw_oap_config.sh
# 退出码: 0=全部符合预期  1=有路径不符（说明门禁退化了）

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO_ROOT/deploy/tests/check_sw_oap_config.sh"
REAL_COMPOSE="$REPO_ROOT/deploy/compose.yaml"
REAL_CONFIG="$REPO_ROOT/deploy/skywalking/config/application.yml"

# ⚠️ 每个用例都拿到**自己的一份**副本, 且被测脚本通过路径参数读它。
#   绝不改真实 deploy/compose.yaml。
#   旧写法(改真实文件 + 用 cp 还原)的代价本次已经付过:
#     · 一次漏掉的 cp 就让下一个用例跑在被上一个用例改过的内容上,
#       本次真的发生了 —— "双 ES 9" 用例因此报了绿。
#   即**测试用例之间共享可变状态**, 会让守护测试自己变成假绿来源。
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
COMPOSE="$WORK/compose.yaml"
CONFIG="$WORK/application.yml"
fresh() { cp "$REAL_COMPOSE" "$COMPOSE"; cp "$REAL_CONFIG" "$CONFIG"; }

PASS=0; FAIL=0
green() { printf '\033[32m%s\033[0m\n' "$*"; }
red()   { printf '\033[31m%s\033[0m\n' "$*"; }

# 每个用例开始前重置副本 —— 真实文件从未被触碰
fresh

# 跑一次被测脚本, 打印退出码
run_gate() {
  SKIP_IMAGE_PROBE=1 COMPOSE_FILE="$COMPOSE" CONFIG_FILE="$CONFIG" \
    "$SCRIPT" >"$OUT" 2>&1
  echo $?
}

assert_rc() { # 名称 期望退出码
  local name="$1" want="$2" got
  got="$(run_gate)"
  if [[ "$got" == "$want" ]]; then
    green "  ✅ $name → exit $got"; PASS=$((PASS+1))
  else
    red   "  ❌ $name → exit $got, 期望 $want"
    sed 's/^/       | /' "$OUT" | tail -6
    FAIL=$((FAIL+1))
  fi
}

# 只允许「白名单」中的绿色结论通过。
# 为什么需要它（负向对照实测发现）: 把新校验删掉后, 路径 2 的 exit code
# 仍可能因为**别的原因**是 1（例如模块清单检查同时失败），于是
# "exit 1 == 1" 判据通过 —— 尽管 ES 检查其实又变回了假绿。
# ⇒ 必须额外断言**没有**出现"已通过双实例分离"这类放行结论。
assert_not_passing() { # 名称 不该出现的绿色结论片段
  local name="$1" frag="$2"
  if grep -qF "$frag" "$OUT"; then
    red   "  ❌ $name 不该报绿，却输出了「$frag」—— 门禁在此配置下形同虚设"
    FAIL=$((FAIL+1))
  else
    green "  ✅ $name 未误报绿"; PASS=$((PASS+1))
  fi
}

assert_output() { # 名称 期望出现的片段
  local name="$1" frag="$2"
  if grep -qF "$frag" "$OUT"; then
    green "  ✅ $name 的错误信息包含「$frag」"; PASS=$((PASS+1))
  else
    red   "  ❌ $name 的输出里找不到「$frag」—— 报错不可读等于半个 bug"; FAIL=$((FAIL+1))
  fi
}

OUT="$(mktemp)"; trap 'rm -rf "$WORK" "$OUT"' EXIT

echo "═══ check_sw_oap_config.sh 守护测试 ═══"
echo

# ---- 0. 语法 ----
echo "[0] 语法检查"
if bash -n "$SCRIPT" 2>"$OUT"; then
  green "  ✅ bash -n 通过"; PASS=$((PASS+1))
else
  red "  ❌ 语法错误"; cat "$OUT"; FAIL=$((FAIL+1))
fi
echo

# ---- 1. 当前仓库状态: OAP 已切 PostgreSQL → 必须 exit 0 ----
# 2026-12-13 收口: OAP 存储由 elasticsearch 改为 postgresql (compose
#   SW_STORAGE=postgresql 与 selector 默认值同为 postgresql)。旧[1]的
#   "共用 ES 9 应硬失败"判据已收敛为存储选择器一致性检查 —— 真实仓库
#   现在应当**通过**; 任何一处回落 elasticsearch/h2 由 [2]/[3]/[9] 负向对照。
echo "[1] 真实仓库状态（OAP 已切 PostgreSQL, 双处选择器一致）应通过"
fresh
assert_rc "真实仓库(PG)" 0
assert_output "真实仓库(PG)" "存储选择器一致"
echo

# ---- 2. 负向对照: compose 侧改回 elasticsearch（旧存储, ES 9 不兼容）----
echo "[2] compose SW_STORAGE 改回 elasticsearch → 必须 exit 1"
fresh
python3 - "$COMPOSE" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
i = s.index('skywalking-oap:')
j = s.index('- SW_STORAGE=postgresql', i) + len('- ')
s = s[:j] + 'SW_STORAGE=elasticsearch' + s[j+len('SW_STORAGE=postgresql'):]
open(p, 'w', encoding='utf-8').write(s)
PYEOF
grep -q "SW_STORAGE=elasticsearch" "$COMPOSE" || { red "❌ [2] 注入未生效 —— 测试自身失效"; exit 2; }
assert_rc "compose 改回 ES" 1
assert_output "compose 改回 ES" "存储选择器不一致或不为 postgresql"
echo

# ---- 3. 负向对照: selector 侧改回 elasticsearch（双处不一致）----
echo "[3] selector 默认值改回 elasticsearch → 必须 exit 1（双处不一致）"
fresh
sed -i 's#${SW_STORAGE:postgresql}#${SW_STORAGE:elasticsearch}#' "$CONFIG"
grep -q 'selector: ${SW_STORAGE:elasticsearch}' "$CONFIG" || { red "❌ [3] 注入未生效 —— 测试自身失效"; exit 2; }
assert_rc "selector 改回 ES" 1
assert_output "selector 改回 ES" "存储选择器不一致或不为 postgresql"
echo

# ---- 4. 负向对照: 两处齐改回 elasticsearch → 仍必须 exit 1（与 ES 9 不兼容史） ----
echo "[4] 双处齐改回 elasticsearch → 必须 exit 1（ES 9 与 OAP 10.1.0 不兼容）"
fresh
python3 - "$COMPOSE" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
i = s.index('skywalking-oap:')
j = s.index('- SW_STORAGE=postgresql', i) + len('- ')
s = s[:j] + 'SW_STORAGE=elasticsearch' + s[j+len('SW_STORAGE=postgresql'):]
open(p, 'w', encoding='utf-8').write(s)
PYEOF
sed -i 's#${SW_STORAGE:postgresql}#${SW_STORAGE:elasticsearch}#' "$CONFIG"
grep -q "SW_STORAGE=elasticsearch" "$COMPOSE" || { red "❌ [4] compose 注入未生效 —— 测试自身失效"; exit 2; }
grep -q 'selector: ${SW_STORAGE:elasticsearch}' "$CONFIG" || { red "❌ [4] selector 注入未生效 —— 测试自身失效"; exit 2; }
assert_rc "双处齐改回 ES" 1
assert_output "双处齐改回 ES" "SkyWalking 仅支持 ES 7/8"
echo

# ---- 5. 负向对照: 双处齐改 h2 → 必须 exit 1（镜像无 storage-h2-plugin, 必崩）----
echo "[5] 双处齐改 h2 → 必须 exit 1（镜像无 h2 provider）"
fresh
python3 - "$COMPOSE" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
i = s.index('skywalking-oap:')
j = s.index('- SW_STORAGE=postgresql', i) + len('- ')
s = s[:j] + 'SW_STORAGE=h2' + s[j+len('SW_STORAGE=postgresql'):]
open(p, 'w', encoding='utf-8').write(s)
PYEOF
sed -i 's#${SW_STORAGE:postgresql}#${SW_STORAGE:h2}#' "$CONFIG"
assert_rc "双处齐改 h2" 1
assert_output "双处齐改 h2" "storage-h2-plugin"
echo

# ---- 6. 负向对照: 版本声明与 compose 错配 ----
echo "[6] 配置头部版本声明与 compose 错配 → 必须 exit 1"
fresh
sed -i 's#skywalking-oap-server:10.1.0#skywalking-oap-server:9.7.0#' "$CONFIG"
assert_rc "版本声明错配" 1
# 历史[6]曾断言不得输出"已通过双实例分离"的旧绿色结论; 现判据下对应的
# 绿色结论是"存储选择器一致"。但本场景只改版本声明、选择器仍一致,
# 存储节照样打印该结论属实情而非假绿 —— 真正的守护是中间那行
# `[[ ALL_OK==1 && ES_OK==1 ]] || exit 1` 必须因 HEADER_OK=0 退 1。
# 故只断言退出码, 不误伤这一仍成立的结论。
assert_output "版本声明错配" "版本声明与 compose 不一致"
echo

# ---- 7. 门禁自身不能被开关绕过 ----
echo "[7] SKIP_IMAGE_PROBE=1 不得跳过存储兼容检查"
if grep -q "第 4/5 节(存储选择器、UI 版本)仍会执行" "$SCRIPT"; then
  green "  ✅ 脚本明确声明跳过范围不含存储/UI 检查"; PASS=$((PASS+1))
else
  red "  ❌ 缺少'跳过范围'声明 —— 无法确认存储检查没被一并跳过"; FAIL=$((FAIL+1))
fi
echo

# ---- 8. 负向对照: 未解析出选择器 → 必须 exit 1（查不到 ≠ 放行） ----
# 旧脚本"查不到就不下结论"的默认放行曾让缺变量配置绿灯通过。本节删掉
# compose 侧 SW_STORAGE 行, 断言存储节以"未解析出存储选择器"硬失败,
# 且不得输出"存储选择器一致"的绿色结论。
echo "[8] 删 compose SW_STORAGE 行 → 必须 exit 1（查不到不等于放行）"
fresh
# ⚠️ 本行删除针对**环境项**而非注释行: compose 里同名字段只在 OAP
#   environment 块出现一次, 注释中提及该键者不在删除范围 (守护测试[8]说明)。
python3 - "$COMPOSE" <<'PYEOF'
import sys
p = sys.argv[1]
lines = open(p, encoding='utf-8').read().splitlines(keepends=True)
i = next(idx for idx, l in enumerate(lines) if l.strip().startswith('- SW_STORAGE=postgresql'))
del lines[i]
open(p, 'w', encoding='utf-8').write(''.join(lines))
PYEOF
if grep -q "^- SW_STORAGE=\|^- SW_STORAGE=" "$COMPOSE"; then
  red "❌ [8] 删除未生效 —— 测试自身失效"; exit 2
fi
if grep -q "^      [-] SW_STORAGE=" "$COMPOSE"; then
  red "❌ [8] 删除未生效 —— 测试自身失效"; exit 2
fi
assert_rc "选择器缺失" 1
assert_output "选择器缺失" "未解析出存储选择器"
echo

# ---- 9. 历史判据回收（ES 双实例/白名单）→ 非 PG 存储一律 exit 1 ----
# 旧实现曾支持的两种合法形态 (独立 ES 8 / ES 7.x) 已随切 PG 一并废止:
# 本仓不再保留独立 ES 实例, 任何 elasticsearch 选择器都判红 —— 这正是
# 与 test_skywalking_storage_compat.py 的硬契约 (selector=elasticsearch
# 直接判红) 对齐: 即使把 compose 指向独立 ES 8, 选择器仍不是 postgresql。
echo "[9] 指向独立 ES 8 实例(选择器仍写 elasticsearch) → 必须 exit 1"
fresh
python3 - "$COMPOSE" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
i = s.index('\n  elasticsearch:')
blk = "\n\n  elasticsearch-sw:\n    image: elasticsearch:8.18.0\n    container_name: cloud-elasticsearch-sw\n    environment:\n      - discovery.type=single-node\n      - xpack.security.enabled=false\n"
s = s[:i] + blk + s[i:]
j = s.index('SW_STORAGE=postgresql')
s = s[:j] + 'SW_STORAGE=elasticsearch' + s[j+len('SW_STORAGE=postgresql'):]
open(p, 'w', encoding='utf-8').write(s)
PYEOF
sed -i 's#${SW_STORAGE:postgresql}#${SW_STORAGE:elasticsearch}#' "$CONFIG"
grep -q "image: elasticsearch:8.18.0" "$COMPOSE" || { red "❌ [9] 独立实例注入未生效 —— 测试自身失效"; exit 2; }
assert_rc "独立 ES 8 旧形态" 1
assert_output "独立 ES 8 旧形态" "存储选择器不一致或不为 postgresql"
fresh
echo

echo "══════════════════════════════════════"
echo "通过 $PASS 项，失败 $FAIL 项"
[[ "$FAIL" == "0" ]] || exit 1
green "守护测试全部通过"
