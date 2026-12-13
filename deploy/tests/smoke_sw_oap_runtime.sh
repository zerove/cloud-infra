#!/usr/bin/env bash
# SkyWalking OAP 最小运行时冒烟 (L3 端到端证据探针)。
#
# 为什么另写本脚本 —— 与既有静态门禁的分工 (2026-12-13 审计结论):
#   deploy/tests/check_sw_oap_config.sh 只做**静态**比对 (镜像 tag / 模块清单 /
#   存储选择器), 且 verify-e2e.sh 已把它升为前置阻断。它自己明写:
#   "静态检查到此为止, 它不能替代真实启动验证"。而 E2E 主流程对 OAP 的
#   **运行时断言为零**: 没有任何一步验证容器健康、agent 上报、段数据落盘或
#   GraphQL 可读 —— 这正是 M7-01 在 ROADMAP 里仍是 ⚠️ ("段数据运行时证据
#   未证实")、而 2026-11-02 审计表里却记 🟢 的口径冲突根源。本脚本补这段。
#
# 五级递进 (任一失败即整体失败, 并打印该级实测证据):
#   S1 容器在跑          cloud-skywalking-oap State.Running=true
#   S2 健康探活          容器 health=healthy, 或容器内 POST 探活应答
#                        (纠正史: 旧路径 /public/graph 在 OAP 10.1.0
#                        实测 404; 只改 /graphql 仍不够 —— GET 实测
#                        405, wget 对 4xx 非零退出, 远程 E2E 实测
#                        health 恒 unhealthy。必须 POST 查询, 实测
#                        {__typename} 返回 200。compose healthcheck
#                        已同步 —— 见 deploy/compose.yaml)
#   S3 agent 真注入      ≥1 个业务容器内 SW_AGENT_ENABLED=true
#                        **且**近 200 行日志出现 "[skywalking] agent enabled"
#                        (只查 env 不够: entrypoint 在 jar 缺失时静默回落无 agent 启动)
#   S4 数据面写          agent 上报后 OAP 存储里出现段记录
#                        (直查 PostgreSQL skywalking 库, 表名先用
#                         information_schema 枚举含 segment 的表再计数 ——
#                         不按类名/记忆猜表名, 见第 5 课)
#   S5 数据面读          GraphQL getAllServices 返回含 ≥1 个业务服务名
#                        (版本强绑定是已知坑: 查询失败/空结果都判 FAIL 并原样
#                         打印响应体, 不静默放行)
#
# 退出码: 0=五级全过  1=断言失败(被测对象真坏)  2=探针不可信(未判定)
#   第 2 类对应本仓库反复踩的坑: podman 卡住/超时 ≠ 容器不存在,
#   取不到值绝不读成假值 (第八课补记一)。
#
# 用法:
#   deploy/tests/smoke_sw_oap_runtime.sh            # 真实环境跑五级
#   deploy/tests/smoke_sw_oap_runtime.sh --self-test # 负向对照 (桩环境, 无需容器)
#
# 环境覆盖 (供负向对照注入桩): SW_SMOKE_RUNNER, SW_OAP_HTTP_PORT,
#   SW_OAP_GRPC_PORT, SW_SMOKE_PG_CONTAINER, SW_SMOKE_SERVICES(空格分隔容器名)

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUNNER="${SW_SMOKE_RUNNER:-}"
if [[ -z "$RUNNER" ]]; then
  if command -v podman >/dev/null 2>&1; then RUNNER=podman
  elif command -v docker >/dev/null 2>&1; then RUNNER=docker
  else echo "PROBE_UNRELIABLE: 无 podman/docker, 无法判定 (exit 2)"; exit 2; fi
fi

OAP_CONTAINER="${SW_SMOKE_OAP_CONTAINER:-cloud-skywalking-oap}"
PG_CONTAINER="${SW_SMOKE_PG_CONTAINER:-cloud-postgres}"
HTTP_PORT="${SW_OAP_HTTP_PORT:-12800}"
GRPC_PORT="${SW_OAP_GRPC_PORT:-11800}"
# 业务容器名直接来自 compose 的 container_name (实测清单, 非猜名)。
SERVICES="${SW_SMOKE_SERVICES:-cloud-gateway cloud-auth cloud-system cloud-file cloud-notification cloud-search}"
WINDOW_MINUTES="${SW_SMOKE_WINDOW_MINUTES:-30}"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
fail_at() { red "FAIL $1: $2"; exit 1; }
probe_dead() { red "PROBE_UNRELIABLE $1: $2 (未判定, exit 2)"; exit 2; }

# 带超时执行探针; 超时/127+ = 探针不可信, 由调用方决定 exit 2, 不在此下结论。
probe() { timeout 15 "$@" 2>/dev/null; }

check_s1_container_running() {
  local out rc
  out="$(probe "$RUNNER" inspect -f '{{.State.Running}}' "$OAP_CONTAINER")"; rc=$?
  [[ $rc -ne 0 || -z "$out" ]] && probe_dead "S1" "$RUNNER inspect $OAP_CONTAINER rc=$rc 取不到状态"
  [[ "$out" == "true" ]] || fail_at "S1" "容器 $OAP_CONTAINER State.Running=$out (期望 true)"
  green "PASS S1 容器运行中 ($OAP_CONTAINER)"
}

check_s2_healthy() {
  local health rc
  health="$(probe "$RUNNER" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$OAP_CONTAINER")"; rc=$?
  [[ $rc -ne 0 ]] && probe_dead "S2" "取不到 health 状态 rc=$rc"
  if [[ "$health" == "healthy" ]]; then
    green "PASS S2 healthy (容器 healthcheck)"; return 0
  fi
  # healthcheck 缺失/starting 时兜底: 容器内 POST 查询探活。GET /graphql
  # 在 OAP 10.1.0 实测 405 (GNU wget 对 4xx 非零退出), 故必须发 POST。
  if probe "$RUNNER" exec "$OAP_CONTAINER" wget -q -O /dev/null --post-data='{"query":"{__typename}"}' --header='Content-Type: application/json' "http://localhost:12800/graphql"; then
    green "PASS S2 healthy (容器内 POST 探活 12800/graphql; health 字段='$health')"; return 0
  fi
  fail_at "S2" "OAP 不健康: health='$health' 且容器内 POST 探活失败"
}

check_s3_agent_injected() {
  local hit="" c env log
  for c in $SERVICES; do
    env="$(probe "$RUNNER" exec "$c" sh -c 'echo ${SW_AGENT_ENABLED:-}')"; rc=$?
    [[ $rc -ne 0 ]] && continue   # 单容器取不到不下结论, 继续看其他容器
    [[ "$env" == "true" ]] || continue
    # env 为真还不够: entrypoint 在 agent jar 缺失时打 WARN 后无 agent 启动,
    # 必须同时看到启用日志行才算真注入 (L1 结构证据 + 触发证据)。
    # 取样必须取**头部**: 启用行由 entrypoint 在 JVM 启动前打出, 业务日志
    # 一长就被挤出尾部窗口 (2026-12-13 远程 E2E 实测: 尾 200 行恒 miss)。
    log="$(probe "$RUNNER" logs "$c" | head -50)"
    if printf '%s' "$log" | grep -q '\[skywalking\] agent enabled'; then
      hit="$c"; break
    fi
  done
  [[ -n "$hit" ]] || fail_at "S3" "业务容器中无一同时满足 SW_AGENT_ENABLED=true 且日志含 '[skywalking] agent enabled' (已查: $SERVICES)"
  green "PASS S3 agent 真注入 (样本容器: $hit)"
}

check_s4_segment_written() {
  # 表名从被测系统枚举 (information_schema), 不手写猜名。
  local tables cnt
  tables="$(probe "$RUNNER" exec "$PG_CONTAINER" psql -U postgres -d skywalking -Atc \
    "SELECT tablename FROM pg_tables WHERE schemaname='public' AND tablename ILIKE '%segment%'")"; rc=$?
  [[ $rc -ne 0 || -z "$tables" ]] && probe_dead "S4" "枚举 segment 表失败 rc=$rc out='$tables'"
  local total=0 t n
  for t in $tables; do
    n="$(probe "$RUNNER" exec "$PG_CONTAINER" psql -U postgres -d skywalking -Atc "SELECT count(*) FROM \"$t\"")"
    [[ "$n" =~ ^[0-9]+$ ]] && total=$((total + n))
  done
  [[ $total -gt 0 ]] || fail_at "S4" "段表非空期望落空: 表 [$tables] 总行数=0 (agent 未上报或 OAP 未落盘)"
  green "PASS S4 段数据已落盘 (表数=$(printf '%s' "$tables" | wc -l) 总行数=$total)"
}

check_s5_graphql_readable() {
  local start end http
  start="$(TZ=Asia/Shanghai date -d "-$WINDOW_MINUTES minutes" '+%Y-%m-%d %H%M' 2>/dev/null)" \
    || probe_dead "S5" "date 计算时间窗失败"
  end="$(TZ=Asia/Shanghai date '+%Y-%m-%d %H%M')"
  local body_file; body_file="$(mktemp)"; trap "rm -f '$body_file'" EXIT
  : > "$body_file"
  # 时间窗以内联字面量写入查询 (不用 variables+$d 形式): 该形式请求体被
  # OAP 拒收 (远程 E2E 实测 400 Failed to parse a JSON document);
  # 内联字面量本地真容器实测 200 并正常返回服务列表。
  http="$(timeout 15 curl -s -o "$body_file" -w '%{http_code}' \
    -X POST "http://127.0.0.1:${HTTP_PORT}/graphql" \
    -H 'Content-Type: application/json' \
    -d "{\"query\":\"{getAllServices(duration:{start:\\\"$start\\\",end:\\\"$end\\\",step:MINUTE}){id name}}\"}" \
    2>/dev/null)"; rc=$?
  [[ $rc -ne 0 || -z "$http" ]] && probe_dead "S5" "curl 12800/graphql rc=$rc"
  [[ "$http" == "200" ]] || fail_at "S5" "GraphQL HTTP=$http, 响应体: $(head -c 400 "$body_file")"
  if grep -qE '"name"[[:space:]]*:[[:space:]]*"(gateway|auth|system|file|notification|search)' "$body_file"; then
    green "PASS S5 GraphQL 可读且含业务服务 (窗 ${start} ~ ${end})"
  else
    fail_at "S5" "GraphQL 返回无业务服务名 (可能 InvalidSyntax 或无数据), 响应体: $(head -c 600 "$body_file")"
  fi
}

run_smoke() {
  echo "SkyWalking OAP 运行时冒烟 (RUNNER=$RUNNER HTTP=$HTTP_PORT 窗口=${WINDOW_MINUTES}min)"
  check_s1_container_running
  check_s2_healthy
  check_s3_agent_injected
  check_s4_segment_written
  check_s5_graphql_readable
  green "RESULT PASS 五级全过 —— 这是 M7-01 升 🟢 所需的 L3 证据 (留存本次输出归档)"
}

# ---- 负向对照 (--self-test): 桩 runner + 桩 GraphQL 服务 -------------------
# 目的 (第四课教训 3): 证明探针真能红。好数据必须 PASS, 空数据/坏语法/
# 容器已死必须 FAIL, podman 超时必须 exit 2 (未判定而非误报 FAIL)。
self_test() {
  local tmp rc failures=0
  tmp="$(mktemp -d)"; trap "rm -rf '$tmp'" EXIT

  # 假 GraphQL HTTP 服务: 按请求体里的时间窗返回不同的桩响应
  cat > "$tmp/fake_oap.py" <<'PYEOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
mode = sys.argv[1]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        ln = int(self.headers.get('Content-Length', 0)); raw = self.rfile.read(ln)
        # 回归守护: variables+$d 形式会被真 OAP 拒收 (远程 E2E 实测 400),
        # 桩对该形态返回 400, 使改回旧形式时自测必红
        if b'\\$d' in raw or b'variables' in raw:
            body = b'Failed to parse a JSON document (stub: variables form rejected)'
            self.send_response(400); self.send_header('Content-Length', str(len(body))); self.end_headers()
            self.wfile.write(body); return
        if mode == 'good':
            body = b'{"data":{"getAllServices":[{"id":"1","name":"notification-service"}]}}'
        elif mode == 'empty':
            body = b'{"data":{"getAllServices":[]}}'
        else:
            body = b'{"errors":[{"message":"InvalidSyntax: fake"}]}'
        self.send_response(200); self.send_header('Content-Type','application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers()
        self.wfile.write(body)
HTTPServer(('127.0.0.1', 0), H).serve_forever()
PYEOF

  # 假 runner: inspect/logs/exec 按 SW_FAKE_STATE 分支
  cat > "$tmp/fakerunner" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  inspect)
    [[ "${SW_FAKE_STATE:-}" == "dead" ]] && { echo false; exit 0; }
    [[ "${SW_FAKE_STATE:-}" == "inspect-timeout" ]] && exit 124
    # S2 无健康字段 (starting) 场景: 逼走兜底 POST 探活 (负向对照 7/8)
    if [[ "${SW_FAKE_STATE:-}" == "nohealth" || "${SW_FAKE_STATE:-}" == "nohealth-badprobe" ]]; then
      case "$*" in *Health*) echo starting;; *) echo true;; esac; exit 0;
    fi
    case "$*" in *Health*) echo healthy;; *) echo true;; esac ;;
  exec)
    shift; shift  # 去掉容器名
    case "$*" in
      *SW_AGENT_ENABLED*) echo true ;;
      *pg_tables*) echo segment ;;
      *"count(*)"*) echo "${SW_FAKE_SEGCOUNT:-3}" ;;
      *wget*)
        # 模拟真 OAP: 只有 POST 探活成功, GET(无 --post-data) 405 非零退出
        [[ "${SW_FAKE_STATE:-}" == "nohealth-badprobe" ]] && exit 8
        case "$*" in *post-data*|*POST*) exit 0;; *) exit 8;; esac ;;
      *) exit 0 ;;
    esac ;;
  logs)
    # S3 改头部取样后: 桩按是否带 --tail 区分。带 --tail 的尾部窗口
    # 只吐业务行 (模拟启用行已被挤出), 不带才吐完整日志 (启用行在头)。
    case "$*" in *--tail*)
      echo 'app log line (tail window)' ;;
    *)
      if [[ "${SW_FAKE_NOLOG:-}" == "1" ]]; then echo '[skywalking] WARN: agent jar not found, falling back to no-agent';
      else echo '[skywalking] agent enabled: service=notification-service oap=cloud-skywalking-oap:11800'; fi ;;
    esac ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$tmp/fakerunner"

  run_case() {  # $1=期望退出码 $2=描述; 其余经环境变量注入
    local want="$1" desc="$2"
    SW_SMOKE_RUNNER="$tmp/fakerunner" bash "$0" >"$tmp/last_case.log" 2>&1; rc=$?
    if [[ $rc -eq $want ]]; then echo "  PASS $desc (rc=$rc)"
    else echo "  FAIL $desc: 期望 rc=$want 实得 rc=$rc; 该例输出:" >&2; sed 's/^/      /' "$tmp/last_case.log" >&2; failures=$((failures+1)); fi
  }

  export SW_SMOKE_PG_CONTAINER=fake-pg
  start_fake() {  # $1=mode; 动态端口写 $tmp/port 后读入 SW_OAP_HTTP_PORT
    cat > "$tmp/fake_oap2.py" <<PYEOF
import sys
sys.argv = ['x', '$1']
exec(open('$tmp/fake_oap.py').read().replace(
  "HTTPServer(('127.0.0.1', 0), H).serve_forever()",
  "srv = HTTPServer(('127.0.0.1', 0), H); open('$tmp/port','w').write(str(srv.server_address[1])); srv.serve_forever()"))
PYEOF
    python3 "$tmp/fake_oap2.py" >/dev/null 2>&1 & FAKE_PID=$!
    for _ in $(seq 1 50); do [[ -s "$tmp/port" ]] && break; sleep 0.1; done
    FAKE_PORT="$(cat "$tmp/port" 2>/dev/null)"; rm -f "$tmp/port"
    export SW_OAP_HTTP_PORT="$FAKE_PORT"
  }
  stop_fake() { kill $FAKE_PID 2>/dev/null; wait $FAKE_PID 2>/dev/null; }

  # 正向: 五级全绿必须 PASS
  start_fake good;   SW_FAKE_STATE=up SW_FAKE_SEGCOUNT=3 run_case 0 "桩好数据五级全过"; stop_fake
  # 负向 1: GraphQL 空列表 (无业务服务) 必须 FAIL
  start_fake empty;  SW_FAKE_STATE=up SW_FAKE_SEGCOUNT=3 run_case 1 "GraphQL 空列表被判 FAIL"; stop_fake
  # 负向 2: GraphQL InvalidSyntax 必须 FAIL
  start_fake bad;    SW_FAKE_STATE=up SW_FAKE_SEGCOUNT=3 run_case 1 "GraphQL 坏语法被判 FAIL"; stop_fake
  # 负向 3: 段表 0 行必须 FAIL (即使 GraphQL 好也不放行 —— 顺序在 S5 前)
  start_fake good;   SW_FAKE_STATE=up SW_FAKE_SEGCOUNT=0 run_case 1 "段表 0 行被判 FAIL"; stop_fake
  # 负向 4: 容器已死必须 FAIL (S1)
  start_fake good;   SW_FAKE_STATE=dead SW_FAKE_SEGCOUNT=3 run_case 1 "容器已死被判 FAIL"; stop_fake
  # 负向 5: agent 未真注入 (日志无启用行) 必须 FAIL —— 用另一桩子: SW_FAKE_NOLOG=1
  # (fakerunner 在 NOLOG 时 logs 不吐启用行, 由环境变量透传给桩)
  start_fake good;   SW_FAKE_STATE=up SW_FAKE_SEGCOUNT=3 SW_FAKE_NOLOG=1 run_case 1 "agent 未注入被判 FAIL"; stop_fake
  # 负向 6: 探针超时 (inspect rc=124) 必须 exit 2 未判定, 而非误报 FAIL
  start_fake good;   SW_FAKE_STATE=inspect-timeout SW_FAKE_SEGCOUNT=3 run_case 2 "探针超时判未判定(exit 2)"; stop_fake
  # 负向 7: health=starting 时兜底 POST 探活成功必须 PASS (S2 兜底正向)
  start_fake good;   SW_FAKE_STATE=nohealth SW_FAKE_SEGCOUNT=3 run_case 0 "health=starting+POST探活成功被判 PASS"; stop_fake
  # 负向 8: health=starting 且 POST 探活失败必须 FAIL (S2 兜底负向)
  start_fake good;   SW_FAKE_STATE=nohealth-badprobe SW_FAKE_SEGCOUNT=3 run_case 1 "health=starting+探活失败被判 FAIL"; stop_fake
  # 负向 9: 启用行只在日志头部 (尾窗无) 时 S3 必须 PASS —— 头部取样回归守护
  # (桩 logs 带 --tail 只吐业务行, 不带吐启用行; 若 S3 改回 --tail 本例即红)
  start_fake good;   SW_FAKE_STATE=up SW_FAKE_SEGCOUNT=3 run_case 0 "启用行仅在头部被判 PASS(S3头部取样)"; stop_fake

  [[ $failures -eq 0 ]] && { green "SELF-TEST PASS 探针负向对照全过 (好数据绿 / 坏数据红 / 探针死未判定)"; return 0; }
  red "SELF-TEST FAIL: $failures 例负向对照未按预期变色 —— 探针不可信"; return 1
}

case "${1:-}" in
  --self-test) self_test ;;
  "") run_smoke ;;
  *) echo "未知参数: ${1:-} (支持 --self-test)"; exit 2 ;;
esac
