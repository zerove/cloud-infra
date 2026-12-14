#!/bin/bash
# Cloud-Infra 本地开发环境启动脚本
# 依赖: podman-compose, curl
# 构建: 使用项目内的 mvnw（无需预先安装 Maven）
#
# 用法:
#   ./up.sh                # 启动基础设施 + 同步配置 (不启动微服务, 用于开发)
#   ./up.sh --full         # 启动全部 (基础设施 + 微服务, 需要先构建镜像)
#   ./up.sh --check        # 检测本地配置与 Nacos 的漂移, 不执行变更
#   ./up.sh --sync         # 仅同步本地配置到 Nacos (不启动基础设施, 不重启容器)
#   ./up.sh --infra        # 仅启动基础设施 (不级联清理数据卷)
#   ./up.sh --self-test    # 仅运行兼容性自检 (不碰容器, 可在 CI 跑)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

# 默认仅基础设施; --full 时含微服务
COMPOSE_ARGS=()
FULL_SERVICES=()
FULL=0
CHECK_ONLY=0
SYNC_ONLY=0
INFRA_ONLY=0
SELF_TEST=0
for arg in "$@"; do
  case "$arg" in
    --full) FULL=1 ;;
    --check) CHECK_ONLY=1 ;;
    --sync) SYNC_ONLY=1 ;;
    --infra) INFRA_ONLY=1 ;;
    --self-test) SELF_TEST=1 ;;
    *) echo "未知参数: $arg (支持 --full --check --sync --infra --self-test)" >&2; exit 1 ;;
  esac
done

# compose.yaml 中 `profiles: ["full"]` 的服务名。
#
# ⚠️ 这里必须用 **compose 的服务名 (services 段下的 key)**, 不是镜像名, 也不是
# container_name。镜像名是 localhost/cloud-infra-gateway, container_name 是
# cloud-gateway, 但服务名就是 gateway。
# 548b9bc 误用了镜像名 (cloud-infra-gateway), 于是即便参数位置正确也会失败。
FULL_SERVICES=(gateway auth system file notification search)

# 探测 podman-compose 是否支持 --profile。
# CI 的 apt 包是 1.0.6 (实测其源码 grep -c profile = 0, 完全无此特性);
# 本地通常是 1.6.0。
compose_supports_profile() {
  podman-compose --help 2>&1 | grep -q -- '--profile'
}

# 拼出最终命令行。兼容两条路径:
#   支持 --profile: `podman-compose --profile full up -d`
#   不支持:        `podman-compose up -d gateway auth ...`
#                   实测 1.0.6 下显式点名确实会绕过 profile 过滤
#                   (最小复现: up -d web 启动 web, up -d infra 则 web/api 均被 skip),
#                   因此回退路径语义等价。
#
# ⚠️ 服务名必须放在 `up -d` **之后**。1.0.6 的 argparse 把第一个位置参数当 command,
# 放前面会得到 "invalid choice: 'gateway'" (2026-10-02 E2E 红灯的直接原因)。
resolve_compose_args() {
  COMPOSE_ARGS=()
  if [ "$FULL" -eq 1 ] && compose_supports_profile; then
    COMPOSE_ARGS+=(--profile full)
  fi
}

# 实际拼出的 `up` 参数列表。放服务名的分支与不放服务名的一律用数组返回,
# 避免未定义数组在 set -u 下展开出错。
compose_up_args() {
  if [ "$FULL" -eq 1 ] && ! compose_supports_profile; then
    printf '%s\n' up -d "${FULL_SERVICES[@]}"
  else
    printf '%s\n' up -d
  fi
}

resolve_compose_args

# ⚠️ 这是本项目最阴的一类环境故障(2026-10-05 实测, 当天踩了两次)。
#   podman 在容器停止时会 truncate healthcheck.log 再写新记录; 若进程在写入前
#   就被杀(容器 crash / 强停 / 本项目反复出现的 malloc 失败崩溃), 就留下一个
#   **0 字节文件**。之后:
#
#     $ podman ps
#     Error: unable to get healthcheck log for <id>: failed to unmarshal ...
#     rc=125, 且 stdout 完全为空
#
#   一个坏文件会让**所有** podman ps / podman-compose 调用失败 ——
#   实测中 podman-compose 因此直接抛 CalledProcessError 而无法执行,
#   连"这个容器还在不在"都查不出来(我一度误判 cloud-postgres 不存在)。
#
# ⚠️ rc=125 是 podman 的错误信号, **不是**超时(124)。本次我先把它当成超时,
#   去找"为什么这么慢", 方向完全错了(第八课: 探针失效被读成别的问题)。
# ⚠️【2026-10-05 修正】损坏**不止 0 字节**一种形态。实测我先按直觉写了
#   `[]` 想修复, podman 报错变成:
#     `readObjectStart: expect { or n, but found [`
#   即它要的是**单个 JSON 对象**。该文件非空, 而原实现有
#   `[ -s "$f" ] && continue`(非空就跳), 于是**恰好跳过了要修的文件** ——
#   守护测试当时全绿, 因为它只造 0 字节文件(见 tests/test_repair_healthcheck_logs.sh 场景 1b)。
#
#   判据因此改为「能否解析」而非「是否为空」。合法内容取自**真实健康容器样本**
#   (不是猜的格式, 第五课):
#     {"Status":"healthy","FailingStreak":0,"Log":[...]}
#   且**必须先验证 JSON 完整**再决定不动: 用 python3 解析, 解析失败才算坏。
#   只看首字符会被 `{"Status":"healthy"`(截断的合法 JSON)骗过。
#
# 修法: 写入合法的空记录。这是**回退自身故障**的修复, 不丢有效数据 ——
#   坏文件本来就没有可解析的数据。
repair_healthcheck_logs() {
  local root d f fixed=0
  root="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/containers/overlay-containers"
  [ -d "$root" ] || return 0
  for d in "$root"/*/; do
    f="$d/healthcheck.log"
    [ -f "$f" ] || continue
    # 判据: 是否是 **podman 能解析的内容**。
    #
    # ⚠️ 这里**不能只用 `json.load` 判断合法性**(2026-10-05 实测踩到):
    #   `[]` 是**合法 JSON**, json.load 成功 -> 会被判为"有效, 不碰";
    #   但 podman 恰恰拒绝它:
    #     readObjectStart: expect { or n, but found [
    #   即 podman 要的是**对象({)或 null(n)**, 不是任意合法 JSON。
    #   守护测试里"非空但格式非法([])"这项就是靠这条判据才能报红。
    #
    # 所以判据 = json.load 成功 **且** 顶层是 dict 或 None。
    # 依据来自 podman 的报错原文, 不是推测(第五课)。
    #
    # 空文件也在这里被覆盖(json.load 对空文件直接失败)。
    # python3 缺失时退回保守行为: 只修 0 字节, 不动非空文件(宁可漏修不可误伤)。
    if command -v python3 >/dev/null 2>&1; then
      if python3 -c '
import json, sys
try:
    v = json.load(open(sys.argv[1], "rb"))
except Exception:
    sys.exit(1)
# podman 的 readObjectStart 只接受对象或 null(报错: expect { or n)
sys.exit(0 if isinstance(v, (dict, type(None))) else 1)
' "$f" 2>/dev/null; then
        continue  # podman 能解析, 不碰
      fi
    else
      [ -s "$f" ] && continue
    fi
    if printf '{"Status":"reset","FailingStreak":0,"Log":null}' >"$f" 2>/dev/null; then
      fixed=$((fixed+1))
    fi
  done
  [ "$fixed" -gt 0 ] && echo "  ✓ 已修复 $fixed 个 podman 无法解析的 healthcheck.log (podman ps 本会因此全面失败)"
  return 0
}

# ---------------------------------------------------------------------------
# 兼容性自检 (--self-test): 不启动任何容器, 验证参数拼装与 compose.yaml 一致。
#
# ⚠️ 为什么不能"跑一次 podman-compose 看退出码"来自检:
#   ① podman-compose --dry-run 在 1.6.0 下**输出为空** (实测 stdout/stderr 均 0 行),
#      探测不到任何东西; 放在 up 之后还会直接 error: unrecognized arguments;
#   ② 本地版本与 CI 不同 (本地 1.6.0 / CI apt 包 1.0.6), 用本地二进制自检
#      等于**永远没演练过 CI 的那条路径** —— 这是 548b9bc 自检方案的根本缺陷。
#
# 因此自检改为两件真正能失败的事:
#   ① 直接解析 compose.yaml 的 services 键, 核对 FULL_SERVICES 集合;
#   ② 用一个 1.0.6 行为桩校验参数**顺序** —— 桩只复刻 argparse 的
#      "第一个位置参数即 command" 这条规则, 与真实 1.0.6 报错一致。
#
# ⚠️ ① 为什么不用 `podman-compose config --services`(2026-10-02 修正):
#   该子命令在 CI 的 1.0.6 上**不存在**, 命令整体报错。原先的 `|| true`
#   把失败吞成空串, 于是自检在 CI 上恒定报 FAIL —— 又一次"本地绿、CI 红"。
#   本地是 1.6.0(支持该子命令), 正是这个版本差让它逃过了本地验证。
#   改为解析 YAML 文本: 不依赖 podman-compose 版本, 两边行为必然一致。
#
# ⚠️ 本自检自身也是负向对照的对象: 把服务名挪回 `up` 之前, 或改回镜像名,
# ① / ② 都必须变红。
# ---------------------------------------------------------------------------
self_test() {
  local failures=0

  echo "自检 1/2: FULL_SERVICES 与 compose.yaml 的服务名一致"
  # 只取 services 块内的顶层键。compose.yaml 里 services 下缩进 2 空格。
  local svc_list svc
  svc_list="$(awk '
    /^services:[[:space:]]*$/ { in_services = 1; next }
    in_services && /^[^[:space:]#]/ { in_services = 0 }
    in_services && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {
      line = $0
      sub(/^  /, "", line)
      sub(/:.*/, "", line)
      print line
    }
  ' "$SCRIPT_DIR/compose.yaml")"
  if [ -z "$svc_list" ]; then
    echo "  FAIL  无法从 compose.yaml 解析出 services 列表"
    failures=$((failures + 1))
  else
    for svc in "${FULL_SERVICES[@]}"; do
      if printf '%s\n' "$svc_list" | grep -qx "$svc"; then
        echo "  PASS  服务名 '$svc' 存在"
      else
        echo "  FAIL  服务名 '$svc' 在 compose.yaml 中不存在"
        failures=$((failures + 1))
      fi
    done
  fi

  echo "自检 2/2: 服务名位于 'up' 之后 (1.0.6 行为桩)"
  # 桩: 复刻 1.0.6 的 argparse —— 第一个位置参数必须是已知 command。
  # 真实 1.0.6 报错为 "argument command: invalid choice: 'gateway'"。
  local stub
  stub="$(mktemp)"
  cat > "$stub" <<'STUB'
#!/usr/bin/env bash
# 复刻 podman-compose 1.0.6: 第一个位置参数被当作 command, 不匹配即报错。
positional=()
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--file|--env-file|-p|--podman-path|--podman-args) shift 2 ;;
    -*) shift ;;
    *) positional+=("$1"); shift ;;
  esac
done
if [ ${#positional[@]} -eq 0 ]; then
  echo "STUB: 缺少 command" >&2
  exit 1
fi
case "${positional[0]}" in
  help|version|wait|systemd|pull|push|build|up|down|ps|run|exec|start|stop|restart|logs|config|port|pause|unpause|kill) ;;
  *) echo "podman-compose: error: argument command: invalid choice: '${positional[0]}'" >&2; exit 2 ;;
esac
echo "STUB_OK command=${positional[0]}"
STUB
  chmod +x "$stub"

  # 在子 shell 里把 compose_supports_profile 打成"不支持", 以覆盖 CI 的 1.0.6 路径。
  if (
    compose_supports_profile() { return 1; }
    FULL=1
    mapfile -t up_args < <(compose_up_args)
    "$stub" "${up_args[@]}"
  ) >/dev/null 2>&1; then
    echo "  PASS  服务名位于 up 之后, 1.0.6 可解析"
  else
    echo "  FAIL  服务名位置或顺序错误, 1.0.6 无法解析 (会得到 invalid choice)"
    failures=$((failures + 1))
  fi

  # 负向对照: 若顺序被改回 "服务名 up -d", 桩必须拒绝。
  if "$stub" "${FULL_SERVICES[0]}" up -d >/dev/null 2>&1; then
    echo "  FAIL  桩未能拒绝错误顺序, 说明自检本身失效"
    failures=$((failures + 1))
  else
    echo "  PASS  桩正确拒绝错误顺序 (负向对照成立)"
  fi

  rm -f "$stub"

  if [ "$failures" -eq 0 ]; then
    echo "自检通过"
    return 0
  fi
  echo "自检失败: $failures 项"
  return 1
}

if [ "$SELF_TEST" -eq 1 ]; then
  ENV_FILE="$PROJECT_ROOT/.env"
  resolve_compose_args
  self_test
  exit $?
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "=== 配置漂移检测模式 (仅比较, 不执行变更) ==="
fi

# 自动生成 .env（仅当不存在时，避免覆盖用户自定义值）
# compose.yaml 中基础设施凭据与微服务密钥均为 ${VAR:?必填} 强制模式
ENV_FILE="$PROJECT_ROOT/.env"
ensure_env() {
  if [ ! -f "$ENV_FILE" ]; then
    if [ -f "$PROJECT_ROOT/.env.example" ]; then
      echo "=== 未检测到 .env, 从 .env.example 生成本地开发配置 ==="
      cp "$PROJECT_ROOT/.env.example" "$ENV_FILE"
    else
      echo "✗ 缺少 .env 且无 .env.example 模板, 请手动创建 .env" >&2
      exit 1
    fi
  else
    echo "=== 使用现有 .env (如需重置请删除后重跑) ==="
  fi

  # 凭据随机化 (2026-11-06 统一): 留空 / 缺失 / 仍是模板占位值 时一律现场生成。
  #
  # 为什么三种情况都要管: 早先只在"新建 .env"分支里替换 AUTH_JWT_SECRET,
  # 于是「手工 cp .env.example .env」和「升级前就已存在的 .env」都会带着
  # 模板里的公开占位值一路跑下去 —— 那个值能通过长度校验, 也不在弱密钥黑名单里,
  # 任何读过本仓库的人都能用它伪造管理员 JWT。仅靠服务端 fail-fast 拦不住它。
  #
  # 只在"值不可用"时才轮换: 每次启动无条件重生成会让已签发的 token 全部失效。
  rotate_secret() {
    _key="$1"
    _placeholder="$2"
    _cur="$(grep -E "^${_key}=" "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
    if [ -z "$_cur" ] || [ "$_cur" = "$_placeholder" ]; then
      _new="$(head -c 48 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 48)"
      if grep -qE "^${_key}=" "$ENV_FILE"; then
        sed -i "s|^${_key}=.*|${_key}=${_new}|" "$ENV_FILE"
      else
        printf '\n%s=%s\n' "$_key" "$_new" >> "$ENV_FILE"
      fi
      echo "  ✓ 已为 $ENV_FILE 生成 ${_key}"
    fi
  }
  rotate_secret AUTH_JWT_SECRET "your_very_secure_jwt_secret_key_at_least_32_chars"
  # 公开示例值即"密钥已公开", 会使内部调用验签 (verify-internal-sign) 形同虚设,
  # 服务侧 InternalCallCrypto 对同一值也会直接拒绝启动 (fail-fast)。
  rotate_secret INTERNAL_CALL_SECRET "cloud-infra-internal-dev-secret"

  # 基础设施口令: 与上面两把同一纪律 —— 留空 / 缺失 / 仍等于已下线的公开模板
  # 弱值时现场生成强口令 (2026-12-13)。历史模板曾把这六把写成固定弱值
  # (password/guest/minio-dev-secret-12345678), 若存量 .env 仍带着它们, 服务端
  # 与客户端口令会同时是公开值; 与 AUTH_JWT_SECRET 同理, 只在"值不可用"时
  # 轮换, 已自定义的强口令不会被每次启动冲掉。
  # ⚠️ 既有数据卷 (pgdata/rabbitmqdata/minio-data) 里的服务端口令只在首次
  #    初始化时写入 —— 轮换 .env 后须同步改服务端凭据 (见计划文档轮换清单),
  #    否则客户端会带着新口令连不上旧口令的服务。本脚本只负责让**新环境**
  #    不再带着公开弱值出生, 不替既有数据卷改口令。
  rotate_secret POSTGRES_PASSWORD "password"
  rotate_secret SPRING_DATASOURCE_PASSWORD "password"
  rotate_secret RABBITMQ_DEFAULT_PASS "guest"
  rotate_secret RABBITMQ_PASSWORD "guest"
  rotate_secret MINIO_ROOT_PASSWORD "minio-dev-secret-12345678"
  rotate_secret MINIO_SECRET_KEY "minio-dev-secret-12345678"

  # 配对同步 (2026-12-13): 上面 rotate_secret 对配对的另一半可能已生成新值而
  # 本半残留旧值 (或反之) —— 客户端与服务端口令不一致直接连不上。故每个
  # 配对组做同值对账: 两半同值则不动; 不一致时以 key_a 为准对齐 key_b
  # 并打印警告 (请核对服务端口令); 一半为空时把空半补上同值。
  # 对账在 rotate_secret 之后执行是安全的, 因为弱值已先被换掉,
  # 对齐只会把"已生成的新值"复制给另一半。
  sync_pair() {
    local _key_a="$1" _key_b="$2"
    local _cur_a _cur_b _new
    _cur_a="$(grep -E "^${_key_a}=" "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
    _cur_b="$(grep -E "^${_key_b}=" "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
    if [ "$_cur_a" = "$_cur_b" ] && [ -n "$_cur_a" ]; then
      return 0  # 两半同值且非空: 无需对账
    fi
    if [ -z "$_cur_a" ] && [ -z "$_cur_b" ]; then
      return 0  # 两半都空: 上方 rotate_secret 已各自生成, 走到此处说明文件刚被写过, 重新对账
    fi
    if [ -n "$_cur_a" ] && [ -n "$_cur_b" ]; then
      # 两半都有值但不一致: 一半是 rotate_secret 刚生成的新值, 另一半是
      # 旧值未被换 (不在弱值名单但与新值不同)。无法区分哪半为准 ——
      # 以先轮换的 key_a 为准对齐 key_b, 并打印警告让维护者核对服务端。
      echo "  ⚠ 配对口令不一致 (${_key_a} != ${_key_b}): 以 ${_key_a} 为准对齐 (请核对服务端口令)" >&2
      sed -i "s|^${_key_b}=.*|${_key_b}=${_cur_a}|" "$ENV_FILE"
      return 0
    fi
    # 一半为空: 把空的那半补上同值。
    _new="${_cur_a:-$_cur_b}"
    local _key _cur
    for _key in "$_key_a" "$_key_b"; do
      _cur="$(grep -E "^${_key}=" "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
      if [ -z "$_cur" ] && grep -qE "^${_key}=" "$ENV_FILE"; then
        sed -i "s|^${_key}=.*|${_key}=${_new}|" "$ENV_FILE"
      elif [ -z "$_cur" ]; then
        printf '\n%s=%s\n' "$_key" "$_new" >> "$ENV_FILE"
      fi
    done
    echo "  ✓ 已为 $ENV_FILE 同步轮换 ${_key_a} / ${_key_b}"
  }
  sync_pair POSTGRES_PASSWORD SPRING_DATASOURCE_PASSWORD
  sync_pair RABBITMQ_DEFAULT_PASS RABBITMQ_PASSWORD
  sync_pair MINIO_ROOT_PASSWORD MINIO_SECRET_KEY

  # 控制台管理员口令: 留空 = 保持 Grafana/Sentinel 镜像默认口令 (本地开发
  # 约定), 不自动随机化 —— 每次启动换口令会让运维忘了当前控制台密码;
  # 但已填入模板弱值 (admin/sentinel) 时与上面同一纪律: 换成独立随机值,
  # 使"本地默认口令"不再本身成为公开弱值。GRAFANA 侧 compose 用 :-admin
  # 回落占位, 本脚本的轮换值会覆盖它; SENTINEL 侧 compose 为强占位 :?,
  # 留空的存量 .env 若手工绕过本脚本 (直接 podman-compose), 解析期即报错。
  rotate_secret GRAFANA_ADMIN_PASSWORD "admin"
  rotate_secret SENTINEL_DASHBOARD_PASSWORD "sentinel"

  # 补齐 NACOS_AUTH_TOKEN: nacos 3.x 要求 Base64 令牌, 留空则容器 exit 255 重启循环。
  # 存量 .env 早于该键, 故即使文件已存在也要回填 (2026-10-17 E2E 实测踩到)。
  if ! grep -qE "^NACOS_AUTH_TOKEN=.+" "$ENV_FILE"; then
    NACOS_TOKEN=$(head -c 32 /dev/urandom | base64 -w0)
    if grep -qE "^NACOS_AUTH_TOKEN=" "$ENV_FILE"; then
      sed -i "s|^NACOS_AUTH_TOKEN=.*|NACOS_AUTH_TOKEN=${NACOS_TOKEN}|" "$ENV_FILE"
    else
      printf '\n# Nacos 3.x 鉴权令牌 (Base64, 解码后 >= 32 字节)\nNACOS_AUTH_TOKEN=%s\n' "$NACOS_TOKEN" >> "$ENV_FILE"
    fi
    echo "  ✓ 已为 $ENV_FILE 生成 NACOS_AUTH_TOKEN"
  fi

  # shellcheck disable=SC1090
  # JAVA_OPTS 含空格与引号, 直接 source 会触发 "command not found";
  # 用 process substitution 过滤掉, 仅导出其余变量
  set -a; source <(grep -v '^JAVA_OPTS=' "$ENV_FILE"); set +a
}
ensure_env

NACOS_URL="http://localhost:8848"

# 配置同步函数: 上传单个文件到 Nacos (v3 admin API)
# 返回 0=已同步, 1=需要更新
nacos_config_diff() {
  local file="$1"
  local filename
  filename=$(basename "$file")
  local remote
# 所有探测型 curl 必须带 --max-time: 无超时单请求可无限阻塞,
# 直接吃光 job 40 分钟预算（2026-12-13, run 49038005369: step 3 无输出 32 分钟）。
# 旧 curl 默认无上限, 服务半死不活时请求可挂死数小时, 而等待循环本身有界,
# 于是病灶只表现为「整步无输出超时取消」。10s 与 verify-e2e.sh 探针口径一致。
  remote=$(curl -sf --max-time 10 "$NACOS_URL/nacos/v3/client/cs/config?dataId=$filename&groupName=DEFAULT_GROUP&namespaceId=public" 2>/dev/null || echo "")
  # v3 API 返回 JSON 包装 {data:{content:...}}, 提取 content 字段
  remote=$(echo "$remote" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('data',{}).get('content',''))" 2>/dev/null || echo "$remote")
  local local_content
  local_content=$(cat "$file")
  if [ "$remote" == "$local_content" ]; then
    echo "  ✓ $filename 无漂移"
    return 0
  else
    if [ -z "$remote" ]; then
      echo "  ✗ $filename 不存在于 Nacos, 需要创建"
    else
      echo "  ✗ $filename 存在漂移"
    fi
    return 1
  fi
}

# 配置同步函数: 上传单个文件到 Nacos (v3 admin API, form-encoded)
# 使用 curl 的 --data-urlencode "content@$file" 让 curl 读文件原文, 保留多行/中文/转义
nacos_config_upload() {
  local file="$1"
  local filename
  filename=$(basename "$file")
  local resp
  local ctype="yaml"
  case "$filename" in
    *.json) ctype="json" ;;
    *.properties) ctype="properties" ;;
    *.xml) ctype="xml" ;;
  esac
  resp=$(curl -sf --max-time 10 -X POST "$NACOS_URL/nacos/v3/admin/cs/config" \
    --data-urlencode "dataId=$filename" \
    --data-urlencode "groupName=DEFAULT_GROUP" \
    --data-urlencode "namespaceId=public" \
    --data-urlencode "type=$ctype" \
    --data-urlencode "content@${file}" 2>/dev/null) || { echo "  ⚠️  导入 $filename 失败 (curl error)"; return 1; }
  # v3 API 返回 {"code":0,"message":"success","data":true} 表示成功
  if echo "$resp" | grep -q '"code":0'; then
    echo "  ✓ 同步 $filename"
    return 0
  else
    echo "  ⚠️  同步 $filename 失败: $resp"
    return 1
  fi
}

# 若仅同步, 直接推 Nacos 后退出 (不起动基础设施, 不重启容器)
if [ "$SYNC_ONLY" -eq 1 ]; then
  NACOS_URL="http://localhost:8848"
  echo "=== Nacos 配置同步模式 (仅推送, 不启动基础设施) ==="
  # 先确认 Nacos 在跑
  if ! curl -sf --max-time 10 "$NACOS_URL/nacos/v3/client/cs/config?dataId=health&groupName=DEFAULT_GROUP&namespaceId=public" > /dev/null 2>&1; then
    echo "✗ Nacos 未就绪 ($NACOS_URL), 请先 ./deploy/up.sh 启动基础设施" >&2
    exit 1
  fi
  CONFIG_DIR="$SCRIPT_DIR/config"
  SYNC_COUNT=0
  for file in "$CONFIG_DIR"/*.yaml "$CONFIG_DIR"/*.json; do
    [ -e "$file" ] || continue
    nacos_config_upload "$file" && SYNC_COUNT=$((SYNC_COUNT+1))
  done
  echo "=== 同步完成: $SYNC_COUNT 个配置 ==="
  exit 0
fi

# 若仅检测, 直接比较配置 (跳过环境操作)
if [ "$CHECK_ONLY" -eq 1 ]; then
  NACOS_URL="http://localhost:8848"
  echo "=== Nacos 配置漂移检测 ==="
  CONFIG_DIR="$SCRIPT_DIR/config"
  DRIFT_COUNT=0
  for file in "$CONFIG_DIR"/*.yaml "$CONFIG_DIR"/*.json; do
    [ -e "$file" ] || continue
    nacos_config_diff "$file" || DRIFT_COUNT=$((DRIFT_COUNT+1))
  done
  if [ "$DRIFT_COUNT" -eq 0 ]; then
    echo "✓ 所有配置无漂移"
    exit 0
  else
    echo "✗ 存在 $DRIFT_COUNT 个漂移配置, 可运行 ./up.sh --sync 同步"
    exit 2
  fi
fi

# ⚠️ 必须放在**任何 podman 调用之前**（包括下面的 down）。
#   空 healthcheck.log 会让 podman ps / podman-compose 全面报错(rc=125),
#   而 down 内部就要调 podman —— 不先修, 连清理都做不了。
repair_healthcheck_logs

echo "=== 1. 停止并清理旧环境 ==="
podman-compose -f "$SCRIPT_DIR/compose.yaml" --env-file "$ENV_FILE" down 2>/dev/null || true
# 清理 Nacos Derby 数据避免自锁/损坏状态（配置每次从 deploy/config 重新同步，
# 服务注册为运行时状态，清空不影响正确性；但可避免 Derby 半初始化导致的重启循环）。
rm -rf "$SCRIPT_DIR/nacos/data/derby-data" "$SCRIPT_DIR/nacos/data/protocol" 2>/dev/null || true
echo "  已停止旧环境 (保留数据卷, 已重置 Nacos 本地状态)"

# ⚠️ 两阶段启动的原因 (2026-10-02, CI E2E run 37050526759 的根因):
#   原来只有一次 `podman-compose up -d`, 把基础设施和 6 个微服务一起拉起,
#   而配置同步放在最后 (原步骤 10)。CI 每次 down 后 deploy/nacos/data 是
#   全新空目录, 于是微服务必然先于配置存在而启动, 报
#   "Could not resolve placeholder 'spring.datasource.url'" 并 Exited (1)。
#   本地不复现是因为那个 bind mount 保留了上次运行的配置残留。
#   修法: 基础设施先起 -> 等 Nacos 就绪 -> 同步配置 -> 再起微服务。
echo "=== 2a. 启动基础设施 (Nacos, PostgreSQL, Redis, RabbitMQ, ES, 监控) ==="
if [ "$CHECK_ONLY" -ne 1 ]; then
  # 只起基础设施: 不带 --profile full, 微服务因此不会被连带拉起。
  # 显式捕获退出码：set -e 下直接失败会丢失上下文；这里先打诊断再 exit。
  # ⚠️ 不能在 `if ! cmd; then rc=$?` 里取 rc —— `!` 使分支内 $? 恒为 0，
  # 会把真实失败伪装成成功退出（2026-11-11 E2E run 42974155608 实证）。
  set +e
  # ⚠️ 外层总超时（2026-12-13, run 49043390540）: podman-compose 对
  #   service_healthy 依赖用 while True 无限重试（源码 check_dep_conditions）,
  #   被依赖服务永远到不了 healthy 时整段 up 无限阻塞, 只能靠任务超时取消。
  #   基础设施侧最慢者 ES 冷启约 180s, 600s 已留足余量; 124 = timeout 到期,
  #   与真实错误退出码可区分（124 不是任何业务脚本的退出码）。
  timeout 600 podman-compose -f "$SCRIPT_DIR/compose.yaml" --env-file "$ENV_FILE" up -d
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "❌ 基础设施 compose up -d 失败 (exit=$rc)" >&2
    podman-compose -f "$SCRIPT_DIR/compose.yaml" --env-file "$ENV_FILE" ps >&2 2>&1 || true
    exit "$rc"
  fi
fi

# 等待 Nacos 就绪
echo "=== 3. 等待 Nacos 就绪 ==="
NACOS_URL="http://localhost:8848"
NACOS_READY=0
# CI/全新环境下 Nacos 3.2 + Derby 首启可能 >60s（初始化 schema + 启动 Console/API），
# 原 30*2s=60s 预算过紧且超时后静默继续，导致后续“上传成功/回读失败”难以归因。
# 180s 与 ES 首启预算对齐；失败必须显式 exit，不能带着未就绪 Nacos 继续。
for i in $(seq 1 90); do
    # Nacos 3.2+ 移除 v1 HTTP API, 使用 v3 open API 探测
    if curl -sf --max-time 10 "$NACOS_URL/nacos/v3/client/cs/config?dataId=health&groupName=DEFAULT_GROUP&namespaceId=public" > /dev/null 2>&1; then
        echo "Nacos 已就绪 (等待 $((i*2))s)"
        NACOS_READY=1
        break
    fi
    if [ $((i % 10)) -eq 0 ]; then
        NACOS_STATE=$(podman inspect -f '{{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} exit={{.State.ExitCode}}' cloud-nacos 2>/dev/null || echo "容器不存在")
        echo "  等待 Nacos... ($i/90, ${i}s) [$NACOS_STATE]"
    else
        echo "等待 Nacos... ($i/90)"
    fi
    sleep 2
done
if [ "$NACOS_READY" -ne 1 ]; then
    NACOS_STATE=$(podman inspect -f '{{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} restart={{.RestartCount}}' cloud-nacos 2>/dev/null || echo "容器不存在")
    echo "❌ Nacos 启动超时 (180s) [$NACOS_STATE]" >&2
    podman logs --tail 40 cloud-nacos 2>&1 || true
    echo "--- nacos 内部日志 tail ---" >&2
    podman exec cloud-nacos sh -c 'tail -n 120 /home/nacos/logs/nacos.log /home/nacos/logs/start.out 2>/dev/null || echo "(无 nacos.log/start.out)"' 2>&1 || true
    exit 1
fi

# 同步配置到 Nacos —— 必须在微服务容器启动之前 (见步骤 1 处的说明)。
# 用 v3 admin API, --data-urlencode content@$file 保证原文多行/中文/转义正确。
echo "=== 3b. 同步配置到 Nacos (微服务启动前) ==="
CONFIG_DIR="$SCRIPT_DIR/config"
SYNC_COUNT=0
for file in "$CONFIG_DIR"/*.yaml "$CONFIG_DIR"/*.json; do
    [ -e "$file" ] || continue
    nacos_config_upload "$file" && SYNC_COUNT=$((SYNC_COUNT+1))
done
echo "=== 同步完成: $SYNC_COUNT 个配置 ==="

# ⚠️ 上传返回成功 ≠ 微服务能读到（CI run 37070818024, 2026-10-03）。
#
#   那次 6 个微服务容器全部创建成功, gateway/auth/system/file 四个都 healthy,
#   只有 notification 与 search 卡住。notification 的真实报错是:
#     WARN  NacosConfigDataLoader - config[dataId=notification-service.yaml] is empty
#     ERROR Could not resolve placeholder 'spring.datasource.url'
#
#   即它在 **22:15:48** 去拉配置时 Nacos 还是空的, 而配置同步在其后才完成。
#   Spring Cloud Nacos 的 ConfigDataLoader 在启动期只拉一次:
#   读到空就当"该 dataId 不存在"直接继续, **不会重试**。
#   于是它带着一个残缺的环境永久启动失败 —— 反复重启也读不到,
#   因为启动上下文里那份空结果已被固化。
#
#   为什么之前没被发现:
#     · 本地 deploy/nacos/data 有残留配置, 配置早就在 Nacos 里, 读多少次都非空;
#     · CI 每次都是全新 Nacos 目录, 才必然撞上。
#   也就是说"配置同步早于微服务启动"这个顺序要求**还不够** ——
#   顺序对了, 但中间缺了"同步确已落地"的确认。
#
# 这里显式回读每个 dataId, 非空才算通过。宁可多等几秒,
# 也不要让服务带着残缺配置反复重启 —— 那种失败在日志里伪装成
# "业务代码有 bug", 排查成本高一个量级。
echo "=== 3c. 回读验证配置已落地 (非空) ==="
CONFIG_READY=0
MISSING_CFG=()
for attempt in $(seq 1 15); do
  MISSING_CFG=()
  for file in "$CONFIG_DIR"/*.yaml "$CONFIG_DIR"/*.json; do
    [ -e "$file" ] || continue
    filename=$(basename "$file")
    content=$(curl -sf --max-time 10 "$NACOS_URL/nacos/v3/client/cs/config?dataId=$filename&groupName=DEFAULT_GROUP&namespaceId=public" 2>/dev/null)
    [ -n "$content" ] || MISSING_CFG+=("$filename")
  done
  if [ "${#MISSING_CFG[@]}" -eq 0 ]; then
    CONFIG_READY=1
    break
  fi
  echo "  配置尚未可读 ($attempt/15), 缺: ${MISSING_CFG[*]}"
  sleep 2
done
if [ "$CONFIG_READY" -eq 1 ]; then
  echo "  ✓ 全部配置可读"
  # Nacos 在同步后可能因 Derby/资源问题重启导致配置丢失；做短暂稳定性确认。
  sleep 3
  for i in $(seq 1 30); do
    if curl -sf --max-time 10 "$NACOS_URL/nacos/v3/client/cs/config?dataId=health&groupName=DEFAULT_GROUP&namespaceId=public" > /dev/null 2>&1; then
      echo "  ✓ Nacos 同步后仍可用 ($((i*2))s 内确认)"
      break
    fi
    [ $i -eq 30 ] && {
      NACOS_STATE=$(podman inspect -f '{{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} restart={{.RestartCount}} oom={{.State.OOMKilled}}' cloud-nacos 2>/dev/null || echo "容器不存在")
      echo "❌ Nacos 在配置同步后不可用 [$NACOS_STATE]" >&2
      podman logs --tail 40 cloud-nacos 2>&1 || true
      podman exec cloud-nacos sh -c 'for f in /home/nacos/logs/nacos.log /home/nacos/logs/start.out /home/nacos/logs/config-server.log /home/nacos/logs/config-fatal.log /home/nacos/logs/naming-server.log /home/nacos/logs/alipay-jraft.log /home/nacos/logs/protocol-raft.log; do [ -f "$f" ] && echo "==> $f <==" && tail -n 60 "$f"; done; echo "--- nacos error grep ---"; grep -nE "ERROR|FATAL|Exception|Caused by|OutOfMemory|Address already|BindException|Login timeout|derby" /home/nacos/logs/*.log 2>/dev/null | tail -40 || echo "(no error matches)"' 2>&1 || true
      exit 1
    }
    sleep 2
  done
  echo "  ✓ 微服务可以安全启动"
else
  # 这里必须 exit: 带着空配置启动服务, 失败会以"业务 bug"的面貌出现在
  # 服务日志里, 而不是以"配置没同步好"的面貌出现在这里。
  echo "❌ 配置在 Nacos 中不可读, 放弃启动微服务: ${MISSING_CFG[*]}" >&2
  echo "   否则服务会报 Could not resolve placeholder, 误导为业务缺陷。" >&2
  exit 1
fi

# 配置已在 Nacos 里, 此时才允许拉起微服务。
if [ "$FULL" -eq 1 ] && [ "$CHECK_ONLY" -ne 1 ]; then
  echo "=== 2b. 启动微服务 (配置已就绪) ==="
  PROFILE_MODE=$(compose_supports_profile && echo yes || echo no)
  echo "  podman-compose profile 支持: $PROFILE_MODE"

  check_microservices_exist() {
    MISSING_SVCS=()
    for svc in "${FULL_SERVICES[@]}"; do
      podman container exists "cloud-$svc" 2>/dev/null || MISSING_SVCS+=("$svc")
    done
    [ "${#MISSING_SVCS[@]}" -eq 0 ]
  }

  mapfile -t UP_ARGS < <(compose_up_args)
  echo "  尝试启动微服务 [primary]: podman-compose -f $SCRIPT_DIR/compose.yaml --env-file $ENV_FILE ${COMPOSE_ARGS[*]-} ${UP_ARGS[*]}" >&2
  # ⚠️ 保持 podman-compose + UP_ARGS/--profile full 在同一逻辑命令中:
  # deploy/tests/test_config_sync_order.py 静态识别"微服务启动点"依赖该模式。
  set +e
  # ⚠️ 同上: 外层总超时。微服务侧依赖链最长（system 223s 最坏启动 + 其后
  #   file/notification/search 依次等）, 取 900s; 124 表示等待到期被截断,
  #   下方容器存在性检查会把未创建项报出来, 不是无声通过。
  timeout 900 podman-compose -f "$SCRIPT_DIR/compose.yaml" --env-file "$ENV_FILE" \
    ${COMPOSE_ARGS[@]+"${COMPOSE_ARGS[@]}"} "${UP_ARGS[@]}"
  UP_RC=$?
  set -e
  echo "  compose 返回码 [primary]: $UP_RC" >&2

  # ⚠️ podman-compose 返回 0 **不等于**微服务起来了（2026-10-03, CI run 37064502008）。
  # 也可能返回非 0 但容器已部分/全部创建。两种情况都以容器实际存在性为准，
  # 同时保留命令/返回码证据。
  sleep 2
  if ! check_microservices_exist; then
    echo "  ⚠️ 首次启动后微服务容器未全部存在 (rc=$UP_RC, 缺: ${MISSING_SVCS[*]})" >&2
    podman-compose -f "$SCRIPT_DIR/compose.yaml" --env-file "$ENV_FILE" ps >&2 2>&1 || true
    # 兜底: 若走的是 profile 路径且部分/全部缺失, 再尝试显式点名服务名。
    # podman-compose 1.5.0 支持 --profile, 但在某些依赖/状态组合下 up 可能未创建
    # profiled 服务; 显式点名在多版本中通常可绕过 profile 过滤。
    if [ "$PROFILE_MODE" = "yes" ]; then
      echo "  尝试兜底: 显式启动 6 个微服务 (不依赖 --profile)..." >&2
      set +e
      timeout 900 podman-compose -f "$SCRIPT_DIR/compose.yaml" --env-file "$ENV_FILE" up -d "${FULL_SERVICES[@]}"
      FB_RC=$?
      set -e
      echo "  compose 返回码 [fallback-explicit]: $FB_RC" >&2
      sleep 2
      check_microservices_exist || true
    fi
  fi

  if [ "${#MISSING_SVCS[@]}" -gt 0 ]; then
    echo "❌ 微服务容器未创建: ${MISSING_SVCS[*]}" >&2
    echo "   排查: FULL=$FULL, compose_supports_profile=$PROFILE_MODE, primary_rc=${UP_RC:-?}, fallback_rc=${FB_RC:-n/a}" >&2
    echo "   实际 primary 参数: ${COMPOSE_ARGS[*]-} ${UP_ARGS[*]}" >&2
    podman-compose -f "$SCRIPT_DIR/compose.yaml" --env-file "$ENV_FILE" \
      ps >&2 2>&1 || true
    for svc in "${FULL_SERVICES[@]}"; do
      echo "--- podman inspect/create 状态: cloud-$svc ---" >&2
      podman inspect --format '{{.State.Status}} exit={{.State.ExitCode}} restart={{.RestartCount}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "cloud-$svc" 2>&1 || echo "(不存在)" >&2
    done
    exit 1
  fi
  echo "  ✓ ${#FULL_SERVICES[@]} 个微服务容器已创建"
fi

# 等待 PostgreSQL 就绪
echo "=== 4. 等待 PostgreSQL 就绪 ==="
for i in $(seq 1 15); do
    if pg_isready -h localhost -p 5432 -U postgres > /dev/null 2>&1; then
        echo "PostgreSQL 已就绪"
        break
    fi
    echo "等待 PostgreSQL... ($i/15)"
    sleep 2
done

# 应用 PostgreSQL 刷盘调优（2026-10-05）
# ⚠️ 为什么必须在这里调, 而不是写在 compose 的 command/environment 里:
#   那两条路都实测过**无效** —— command 的 -c 被 podman-compose 丢弃成 ["postgres"],
#   PG_* 环境变量该镜像 entrypoint 不转换。唯一可靠入口是 ALTER SYSTEM。
#   详见 deploy/postgres-tuning.conf 与 apply-postgres-tuning.sh 的注释。
# ⚠️ 失败不阻断启动: 调优是性能项, 不该让整个环境起不来。
echo "--- 应用 PostgreSQL 调优 ---"
if ! bash "$SCRIPT_DIR/apply-postgres-tuning.sh"; then
    echo "⚠️  PostgreSQL 调优未完全生效, 继续启动(性能项, 不阻断)"
fi

# 等待 Redis 就绪
echo "=== 5. 等待 Redis 就绪 ==="
for i in $(seq 1 10); do
    if podman exec cloud-redis redis-cli ping > /dev/null 2>&1; then
        echo "Redis 已就绪"
        break
    fi
    [ $i -eq 10 ] && { echo "❌ Redis 启动超时"; exit 1; }
    echo "等待 Redis... ($i/10)"
    sleep 2
done

# 等待 RabbitMQ 就绪
echo "=== 6. 等待 RabbitMQ 就绪 ==="
for i in $(seq 1 10); do
    if curl -sf --max-time 10 http://localhost:15672 > /dev/null 2>&1; then
        echo "RabbitMQ 已就绪"
        break
    fi
    [ $i -eq 10 ] && { echo "❌ RabbitMQ 启动超时"; exit 1; }
    echo "等待 RabbitMQ... ($i/10)"
    sleep 2
done

# 等待 Elasticsearch 就绪
echo "=== 7. 等待 Elasticsearch 就绪 ==="
# ⚠️ 预算从 15 次(30s) 提到 90 次(180s)。2026-10-02 实测: 干净环境下 ES 8.18.0
# 冷启动到 / 接受请求需 **48 秒** (mem_limit=1g, ES_JAVA_OPTS=-Xms512m -Xmx512m,
# oom=false)。原先 30s 预算必然超时 —— 这正是 E2E run 37023488729 / 37027922148
# 连续两次红灯的真因, 而失败消息又被 'compose 启动失败' 的措辞掩盖成另一个问题。
# 180s 是首启预算; 之后重启因数据卷已存在会快得多。
for i in $(seq 1 90); do
    if curl -sf --max-time 10 http://localhost:9200 > /dev/null 2>&1; then
        echo "Elasticsearch 已就绪 (等待 $((i*2))s)"
        break
    fi
    # ES 首启阶段会反复 OOM 重启, 提前把真实原因打出来, 不要让它静默耗尽预算
    if [ $((i % 15)) -eq 0 ]; then
        ES_STATE=$(podman inspect -f '{{.State.Status}} oom={{.State.OOMKilled}} exit={{.State.ExitCode}}' cloud-elasticsearch 2>/dev/null || echo "容器不存在")
        echo "  等待 Elasticsearch... ($i/90, ${i}s) [$ES_STATE]"
    fi
    [ $i -eq 90 ] && { echo "❌ Elasticsearch 启动超时 (180s) [$ES_STATE]"; podman logs --tail 20 cloud-elasticsearch 2>&1 || true; exit 1; }
    sleep 2
done

# 7b. 调低 ES 磁盘水位阈值
#
# 2026-10-03: CI E2E run 37059177909 里 cloud-search 启动失败, 根因不在业务代码:
#   cloud-elasticsearch 日志:
#     flood stage disk watermark [95%] exceeded ...
#     free: 1.3gb[1.8%], all indices on this node will be marked read-only
#   search-service 侧:
#     DataAccessResourceFailureException: status: 400, [es/indices.exists]
#
# 关键不只在百分比, 更在 ES 的 max_headroom 语义:
# 实际触发线 = max(百分比, 总容量 - max_headroom)。默认
# flood_stage.max_headroom=100GB / high.max_headroom=150GB,
# 而 runner 磁盘总共才十几 GB —— 对 CI 环境而言这套官方默认值
# 相当于"几乎立刻判定磁盘已满"。那是为大规模集群设计的, 用在小磁盘
# 测试环境必然误判。
#
# ⚠️ 为什么用 API 而非环境变量或 elasticsearch.yml（两者都实测无效）:
#   ① 环境变量 `cluster.routing.*` —— 实测容器内确实存在该变量, 但
#      _cluster/settings 读回仍是 95%/100GB, 即 ES 完全不认;
#   ② `elasticsearch.yml` 挂载 —— 文件确实进了容器, 集群也能正常起,
#      但把 flood_stage 设为 0% 时 ES 报错说的是 "high disk watermark
#      [90%]" 而非 yml 里写的 98%, 证明 yml 根本没被读取;
#   ③ `command: elasticsearch -E ...` —— ES 8.18 的 server-cli 会丢弃 -E,
#      容器内 ps 可见 -E 没进入 java 进程;
#   ④ `command: -E ...` —— 直接启动失败:
#      "exec: -E: invalid option"。
#   唯一实测有效的是 PUT _cluster/settings: 返回 acknowledged:true,
#   读回值与写入完全一致。
#   用 persistent 而非 transient —— transient 语义重启即失。
echo "=== 7b. 调整 ES 磁盘水位阈值 (小磁盘环境) ==="
ES_SETTINGS_PAYLOAD='{"persistent":{
  "cluster.routing.allocation.disk.watermark.low":"97%",
  "cluster.routing.allocation.disk.watermark.high":"98%",
  "cluster.routing.allocation.disk.watermark.flood_stage":"99%",
  "cluster.routing.allocation.disk.watermark.low.max_headroom":"1GB",
  "cluster.routing.allocation.disk.watermark.high.max_headroom":"1GB",
  "cluster.routing.allocation.disk.watermark.flood_stage.max_headroom":"1GB",
  "cluster.routing.allocation.disk.watermark.flood_stage.frozen":"99%",
  "cluster.routing.allocation.disk.watermark.flood_stage.frozen.max_headroom":"1GB"
}}'
if ES_RESP=$(curl -sf --max-time 10 -X PUT http://localhost:9200/_cluster/settings \
      -H 'Content-Type: application/json' -d "$ES_SETTINGS_PAYLOAD" 2>/dev/null) \
   && echo "$ES_RESP" | grep -q '"acknowledged":true'; then
  echo "  ✓ ES 磁盘水位阈值已下调 (flood_stage=99%, max_headroom=1GB)"
else
  # 不阻断: 这是兜底优化, 设不上会退回原默认值并再次触发 flood stage,
  # 所以必须显式告警 —— 静默失败等于把同一个坑留给下一个人。
  echo "  ⚠️  ES 磁盘水位阈值设置失败: ${ES_RESP:-无响应}" >&2
  echo "      小磁盘环境 (如 CI runner) 下 ES 可能再次进入 flood stage," >&2
  echo "      表现为 search-service 报 indices.exists status 400。" >&2
fi

# 等待 Prometheus 就绪
echo "=== 8. 等待 Prometheus 就绪 ==="
for i in $(seq 1 10); do
    if curl -sf --max-time 10 http://localhost:19090/-/healthy > /dev/null 2>&1; then
        echo "Prometheus 已就绪"
        break
    fi
    [ $i -eq 10 ] && { echo "⚠️ Prometheus 启动超时，请手动检查监控服务"; }
    echo "等待 Prometheus... ($i/10)"
    sleep 2
done

# 等待 Sentinel Dashboard 就绪
echo "=== 9. 等待 Sentinel Dashboard 就绪 ==="
for i in $(seq 1 10); do
    if curl -sf --max-time 10 http://localhost:8858 > /dev/null 2>&1; then
        echo "Sentinel Dashboard 已就绪"
        break
    fi
    [ $i -eq 10 ] && { echo "⚠️ Sentinel Dashboard 启动超时，请手动检查"; }
    echo "等待 Sentinel Dashboard... ($i/10)"
    sleep 2
done

echo ""
echo "=== 本地开发环境已就绪 ==="
echo "  Nacos:      控制台 http://localhost:18080 (API: $NACOS_URL)"
echo "  PostgreSQL: localhost:5432/cloud_infra"
echo "  Redis:      localhost:16379"
echo "  RabbitMQ:   localhost:15672 (管理界面)"
echo "  ES:         http://localhost:9200"
echo "  Prometheus: http://localhost:19090"
echo "  Alertmanager: http://localhost:9093"
echo "  Grafana:    http://localhost:3000 (admin/admin)"
echo "  Loki:       http://localhost:3100"
echo "  Jaeger:     http://localhost:16686"
echo "  Sentinel:   http://localhost:8858 (sentinel/sentinel)"
echo ""
echo "下一步: 在 IDE 中启动各微服务，或运行 mvn spring-boot:run"
