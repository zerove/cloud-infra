#!/usr/bin/env bash
# 校验 SkyWalking OAP 的 application.yml 与 compose 镜像 tag 是否版本对齐。
#
# 背景 (2026-10-03 实测): 本仓库曾出现**双向版本错配**——
#   compose 用 apache/skywalking-oap-server:9.7.0,
#   而 deploy/skywalking/config/application.yml 是从 10.1.0/11.x 抄来后又手工删减的
#   (官方 9.7.0 有 37 个模块块, 本文件曾只剩 23 个), 于是 OAP **从未成功启动过**,
#   崩溃循环 restarts=51 却因为 depends_on 只等 service_started 而被当成"已就绪"。
#
#   错配表现为两类硬失败:
#     ProviderNotFoundException : 配置块引用了镜像没有的 provider (如 storage:h2)
#     ModuleNotFoundException   : 模块间依赖缺失 (如 receiver-event 依赖 event-analyzer)
#   两类都只在**真正重建容器**时才暴露, 所以必须有这个前置门禁。
#
# 本脚本做两件事 (都不依赖网络/容器, 可在 CI 与本地离线跑):
#   1. 从 compose 解析 OAP 镜像 tag, 与本仓 application.yml 的头部声明比对;
#   2. 用镜像内官方 application.yml 的模块清单做差集, 双向报出多出/缺失的模块。
#
# 用法:
#   deploy/tests/check_sw_oap_config.sh              # 用 compose 里的 tag
#   deploy/tests/check_sw_oap_config.sh 10.1.0       # 指定 tag
#   SKIP_IMAGE_PROBE=1 deploy/tests/check_sw_oap_config.sh   # 跳过第 2 项(无镜像时)
#
# 退出码: 0=对齐  1=错配(给出差异)  2=用法/环境错误

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# ⚠️ 这两个路径曾**写死**, 导致守护测试只能改真实 deploy/compose.yaml。
#   于是: (a) 测试中途崩溃会把仓库留在被改坏的状态(靠 trap 兜底, 仍不可靠);
#   (b) 各用例必须手动 cp 还原, 一旦漏掉就**串味** —— 本次就真的串了:
#       用例 4 跑在用例 3 未还原的副本上, 变成"两个 elasticsearch-sw",
#       awk 取到第一个, 于是本该报红的"双 ES 9"报了绿。
#   正确做法: 被测脚本接受路径覆盖, 测试在临时目录里各用各的副本, 永不碰真实文件。
COMPOSE_FILE="${COMPOSE_FILE:-$REPO_ROOT/deploy/compose.yaml}"
CONFIG_FILE="${CONFIG_FILE:-$REPO_ROOT/deploy/skywalking/config/application.yml}"
IMAGE_REPO="apache/skywalking-oap-server"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }

# ---------- 1. 解析 tag ----------
resolve_tag() {
  if [[ $# -ge 1 && -n "${1:-}" ]]; then
    echo "$1"; return 0
  fi
  [[ -f "$COMPOSE_FILE" ]] || { red "找不到 $COMPOSE_FILE"; return 2; }
  # 只在 skywalking-oap 服务块内取 image:, 避免匹配到别处的镜像行
  awk '
    /^  skywalking-oap:/ {inblk=1; next}
    inblk && /^  [a-zA-Z0-9_-]+:/ {inblk=0}
    inblk && $1=="image:" && $2 ~ /skywalking-oap-server/ {print $2; exit}
  ' "$COMPOSE_FILE" | sed 's/.*://'
}

TAG="$(resolve_tag "${1:-}")"
if [[ -z "$TAG" ]]; then
  red "未能从 compose 解析出 OAP 镜像 tag"; exit 2
fi

echo "compose 中的 OAP 镜像 tag : $TAG"
echo "配置文件                    : ${CONFIG_FILE#$REPO_ROOT/}"
echo

# ---------- 2. 配置头部声明的版本 ----------
DECLARED=""
if [[ -f "$CONFIG_FILE" ]]; then
  DECLARED="$(grep -oE 'skywalking-oap-server:[0-9]+\.[0-9]+\.[0-9]+' "$CONFIG_FILE" | head -1 | sed 's/.*://')"
else
  red "找不到 $CONFIG_FILE"; exit 2
fi

if [[ -z "$DECLARED" ]]; then
  yellow "⚠️  配置头部未声明镜像版本 —— 请在文件开头写明"
  yellow "    '基于官方 apache/skywalking-oap-server:X.Y.Z 的 application.yml 同步'"
  yellow "    否则下一个人无从判断该配置对应哪个镜像。"
  HEADER_OK=0
elif [[ "$DECLARED" != "$TAG" ]]; then
  red "❌ 版本声明与 compose 不一致"
  red "   配置声明 : $DECLARED"
  red "   compose  : $TAG"
  HEADER_OK=0
else
  green "✅ 版本声明一致 ($DECLARED)"
  HEADER_OK=1
fi
echo

ALL_OK=$HEADER_OK
# 本脚本用 `set -u`，而被 SKIP_IMAGE_PROBE 等条件跳过的分支仍可能在
# 末尾的提示语里被引用。统一预初始化，避免"某个开关组合下直接报错退出"
# ——那会被当成检查失败，掩盖真实结论 (2026-10-03 实测拄过两次)。
MODULES_OK=1
ES_OK=1
UI_OK=1
# 末尾的提示语会引用 $RUNNER，即便跳过镜像比对也不能让它未定义 (set -u)。
RUNNER="podman"; command -v podman >/dev/null 2>&1 || RUNNER="docker"

# ---------- 3. 模块清单差集 (需镜像) ----------
if [[ "${SKIP_IMAGE_PROBE:-0}" == "1" ]]; then
  yellow "SKIP_IMAGE_PROBE=1 —— 跳过模块清单比对"
  echo
  echo "──────────────────────────────────────────────"
  echo "跳过的是**模块清单**比对; 第 4/5 节(存储选择器、UI 版本)仍会执行。"
  echo "原因: 存储选择器错配 (ES 9 冲突 / h2 无 provider) 会导致 OAP **必然**启动失败 (已实测 100%),"
  echo "      它不依赖镜像内配置, 不该被'跳过模块比对'一并带过。"
  echo "      本节 2026-10-03 修复过一个真实假绿: 早前这里直接 exit 0,"
  echo "      导致 SKIP_IMAGE_PROBE=1 时存储兼容检查从未被执行过。"
  echo "      2026-12-13 OAP 切 PostgreSQL 后, 旧 ES 双实例判据收敛为存储选择器一致性检查。"
fi

if [[ "${SKIP_IMAGE_PROBE:-0}" != "1" ]]; then
if ! command -v podman >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
  yellow "⚠️  无 podman/docker —— 跳过模块清单比对 (仅完成版本声明检查)"
fi

if command -v podman >/dev/null 2>&1 || command -v docker >/dev/null 2>&1; then
RUNNER="podman"; command -v podman >/dev/null 2>&1 || RUNNER="docker"

OFFICIAL_MODULES="$(mktemp)"; REPO_MODULES="$(mktemp)"
trap 'rm -f "$OFFICIAL_MODULES" "$REPO_MODULES"' EXIT

if ! $RUNNER run --rm --entrypoint sh "$IMAGE_REPO:$TAG" -c \
     'grep -oE "^[a-z][a-z0-9-]*:" /skywalking/config/application.yml | tr -d ":" | sort -u' \
     > "$OFFICIAL_MODULES" 2>/dev/null; then
  yellow "⚠️  无法拉取/读取镜像 $IMAGE_REPO:$TAG 的配置 —— 跳过模块清单比对"
else
  grep -oE '^[a-z][a-z0-9-]*:' "$CONFIG_FILE" | tr -d ':' | sort -u > "$REPO_MODULES"

EXTRA="$(comm -13 "$OFFICIAL_MODULES" "$REPO_MODULES")"   # 配置有、镜像官方无
MISSING="$(comm -23 "$OFFICIAL_MODULES" "$REPO_MODULES")" # 镜像官方有、配置无

MODULES_OK=1
if [[ -n "$EXTRA" ]]; then
  red "❌ 配置中存在镜像 $TAG 没有的模块 (启动会抛 ModuleNotFoundException):"
  echo "$EXTRA" | sed 's/^/     /'
  MODULES_OK=0
fi
if [[ -n "$MISSING" ]]; then
  red "❌ 配置缺失镜像 $TAG 官方自带的模块 (启动会抛 'X module is required by Y'):"
  echo "$MISSING" | sed 's/^/     /'
  MODULES_OK=0
fi

if [[ "$MODULES_OK" == "1" ]]; then
  green "✅ 模块清单与镜像 $TAG 完全对齐 (共 $(wc -l < "$OFFICIAL_MODULES") 个模块)"
else
  ALL_OK=0
fi
fi   # 关闭: if 镜像可读
fi   # 关闭: if RUNNER 存在
fi   # 关闭: if SKIP_IMAGE_PROBE != 1

echo
echo "──────────────────────────────────────────────"
echo "若确实需要增删模块, 请同步确认:"
echo "  1. 该模块的 provider jar 确实存在于镜像 oap-libs/"
echo "     $RUNNER run --rm --entrypoint sh $IMAGE_REPO:$TAG \\"
echo "       -c 'ls /skywalking/oap-libs/ | grep -i <module>'"
echo "  2. 依赖它的模块不会因此报 'module is required by'"
echo "  3. 用**同一份配置 + 同一套依赖**实测启动一次, 而不是只看配置"
echo

[[ "$HEADER_OK" == "1" && "$MODULES_OK" == "1" ]] || exit 1

# ---------- 4. 存储兼容 (SkyWalking 只支持 ES 7/8, 本仓 OAP 已切 PostgreSQL) ----------
# 历史背景 (2026-12-13 收口): OAP 曾与 search 共用 ES 9.0.3, 而 SkyWalking
#   只支持 ES 7/8, OAP 启动抛 Unsupported version: ElasticSearch 9.0 +
#   ProviderNotFoundException(storage:h2) 双重必崩。2026-12-13 已把 OAP 存储
#   切为 PostgreSQL (compose SW_STORAGE=postgresql, selector 默认同为
#   postgresql, 由 test_skywalking_storage_compat.py 守护双处一致)。
# 本节随之收敛为**存储选择器一致性**检查, 取代旧"ES 双实例分离"判据:
#   - compose 的 SW_STORAGE 与 selector 默认值必须同为 postgresql;
#   - 任一处回落 elasticsearch/h2/空值即硬失败 (镜像无 h2 provider 必崩;
#     ES 9 与 OAP 10.1.0 不兼容);
#   - 未解析出任一值同样硬失败 —— "查不到就不下结论"曾让旧检查在缺变量时
#     静默放行 (见 SKIP 分支教训), 存储形态缺失时必须响。
# 旧判据 (双 ES 分离/白名单 7-8) 的负向对照见 test_check_sw_oap_config.sh
#   的 [2]/[3]/[9]: 把任一处改回 elasticsearch 必须 exit 1。
if [[ -f "$COMPOSE_FILE" ]]; then
SW_STORAGE_COMPOSE="$(awk '
  /^  skywalking-oap:/ {inblk=1; next}
  inblk && /^  [a-zA-Z0-9_-]+:/ {inblk=0}
  inblk && $0 ~ /SW_STORAGE=/ && $0 !~ /^[[:space:]]*#/ {
    line=$0; sub(/.*SW_STORAGE=/, "", line); sub(/[^A-Za-z0-9_-].*/, "", line); print line; exit
  }
' "$COMPOSE_FILE")"
SW_STORAGE_SELECTOR="$(sed -n 's/.*selector:[[:space:]]*${SW_STORAGE:\([^}]*\)}.*/\1/p' "$CONFIG_FILE" | head -1)"

ES_OK=1
if [[ -z "$SW_STORAGE_COMPOSE" || -z "$SW_STORAGE_SELECTOR" ]]; then
  red "❌ 未解析出存储选择器: compose SW_STORAGE='$SW_STORAGE_COMPOSE', selector 默认值='$SW_STORAGE_SELECTOR'。"
  red "   存储形态必须显式声明 —— 查不到不等于兼容, 静默放行曾让 OAP 必崩配置绿灯通过。"
  ES_OK=0
elif [[ "$SW_STORAGE_COMPOSE" != "postgresql" || "$SW_STORAGE_SELECTOR" != "postgresql" ]]; then
  red "❌ 存储选择器不一致或不为 postgresql (compose='$SW_STORAGE_COMPOSE', selector='$SW_STORAGE_SELECTOR')。"
  red "   SkyWalking 仅支持 ES 7/8, 本仓 ES 9.0.3 与 OAP 10.1.0 不兼容 (Unsupported version: ElasticSearch 9.0);"
  red "   h2 亦不可用 (镜像无 storage-h2-plugin/StorageModuleProvider, ProviderNotFoundException 必崩)。"
  red "   ⇒ 两处必须同为 postgresql (库由 postgres-init 预建, 见 compose 注释)。"
  ES_OK=0
else
  green "✅ 存储选择器一致 (compose 与 selector 同为 postgresql)"
fi

  # ---------- 5. UI 与 OAP 版本一致 ----------
  # 二者通过 GraphQL 交互, 跨小版本可能有字段变更。
  # 本轮就出现过 OAP 升 10.1.0 而 UI 留在 10.2.0 的错开状态 —— 未实测即引入。
  UI_IMAGE="$(awk '
    /^  skywalking-ui:/ {inblk=1; next}
    inblk && /^  [a-zA-Z0-9_-]+:/ {inblk=0}
    inblk && $1=="image:" {print $2; exit}
  ' "$COMPOSE_FILE" | sed 's/.*://')"

  if [[ -n "$UI_IMAGE" ]]; then
    if [[ "$UI_IMAGE" == "$TAG" ]]; then
      green "✅ skywalking-ui($UI_IMAGE) 与 skywalking-oap($TAG) 版本一致"
    else
      yellow "⚠️  skywalking-ui 为 $UI_IMAGE, 但 skywalking-oap 为 $TAG —— 版本错开"
      yellow "    UI↔OAP 通过 GraphQL 交互, 跨小版本可能有字段变更。"
      yellow "    建议对齐后实测一次 (verify-e2e.sh 会覆盖 UI 可达性)。"
    fi
  fi
fi

echo
echo "──────────────────────────────────────────────"
echo "静态检查到此为止。**它不能替代真实启动验证** ——"
echo "配置类问题只有真正跑一次 OAP 才会暴露 (本文件就是这么被发现的)。"
echo

[[ "$ALL_OK" == "1" && "$ES_OK" == "1" ]] || exit 1
exit 0
