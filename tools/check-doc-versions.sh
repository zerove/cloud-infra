#!/usr/bin/env bash
# 文档版本漂移检测（P1-H3 配套防回归）
# 校验 README 等文档中声明的关键依赖版本与根 pom 属性一致。
# 失败即退出非零，供 CI quality-gate 调用。

set -euo pipefail
cd "$(dirname "$0")/.."

fail=0

pom_prop() {
    # 提取根 pom <properties> 中的版本属性值
    grep -oE "<$1>[^<]+</$1>" pom.xml | head -1 | sed -E "s/<\/?$1>//g"
}

expect_doc_contains() {
    local version="$1" label="$2"
    if grep -q "$version" README.md; then
        echo "✅ $label (README 声明 $version)"
    else
        echo "❌ $label 版本漂移: pom=$version, README 未声明或不一致"
        fail=1
    fi
}

echo "== 文档版本与 pom 对齐检查 =="

MP_VERSION=$(pom_prop mybatis-plus.version)
JJWT_VERSION=$(pom_prop jjwt.version)
REDISSON_VERSION=$(pom_prop redisson.version)
SB_VERSION=$(pom_arg_or_empty() { :; }; pom_prop spring-boot.version)

[[ -n "$MP_VERSION" ]] && expect_doc_contains "$MP_VERSION" "MyBatis Plus" || { echo "❌ 根 pom 缺少 mybatis-plus.version 属性"; fail=1; }
if [[ -n "$JJWT_VERSION" ]]; then
    if grep -qE "jjwt[ (]*${JJWT_VERSION}" README.md; then
        echo "✅ jjwt (README 声明 $JJWT_VERSION)"
    else
        echo "❌ jjwt 版本漂移: pom=$JJWT_VERSION"
        fail=1
    fi
else
    echo "⚠️  根 pom 无 jjwt.version 属性（可能声明于子模块），跳过"
fi

[[ -n "$REDISSON_VERSION" ]] && expect_doc_contains "$REDISSON_VERSION" "Redisson" || { echo "❌ 根 pom 缺少 redisson.version 属性"; fail=1; }

# --- ARCHITECTURE 状态行守护 (2026-12-13 补): 此前头部 v1.0.0 (2026-09-01) 钉死无人发现, 因脚本从不查 ARCHITECTURE.md
# ① 栈版本: ARCHITECTURE 必须声明与 pom 一致的 Spring Boot 版本
if [[ -n "$SB_VERSION" ]]; then
    if grep -q "Spring Boot ${SB_VERSION}" ARCHITECTURE.md; then
        echo "✅ ARCHITECTURE Spring Boot 版本与 pom 一致 ($SB_VERSION)"
    else
        echo "❌ ARCHITECTURE Spring Boot 版本漂移: pom=$SB_VERSION, 文档未声明该版本"
        fail=1
    fi
else
    echo "⚠️  根 pom 无 spring-boot.version 属性，跳过 ARCHITECTURE 版本检查"
fi

# ② 最新正式 tag: ARCHITECTURE 的 git tag 行不得落后于最新非 rc 正式 tag
LATEST_STABLE_TAG=$(git tag --sort=-creatordate 2>/dev/null | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
if [[ -n "$LATEST_STABLE_TAG" ]]; then
    DOC_TAG=$(grep -oE '最新发布 tag `v[0-9]+\.[0-9]+\.[0-9]+`' ARCHITECTURE.md | head -1 | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    if [[ -n "$DOC_TAG" && "$DOC_TAG" == "$LATEST_STABLE_TAG" ]]; then
        echo "✅ ARCHITECTURE git tag 行与最新正式 tag 一致 ($LATEST_STABLE_TAG)"
    else
        echo "❌ ARCHITECTURE git tag 行漂移: 文档=$DOC_TAG, 最新正式 tag=$LATEST_STABLE_TAG"
        fail=1
    fi
else
    echo "⚠️  无 git tag 可比对，跳过 ARCHITECTURE tag 检查"
fi

# ③ 完成口径计数: ARCHITECTURE 的 🟢 计数须与 ROADMAP 双口径行一致
ARCH_GREEN=$(grep -oE '🟢 [0-9]+ 项' ARCHITECTURE.md | head -1 | grep -oE '[0-9]+' | head -1 || true)
ROADMAP_GREEN=$(grep -oE '真实完成 \*\*[0-9]+\*\*' ROADMAP.md | head -1 | grep -oE '[0-9]+' | head -1 || true)
if [[ -n "$ARCH_GREEN" && -n "$ROADMAP_GREEN" ]]; then
    if [[ "$ARCH_GREEN" == "$ROADMAP_GREEN" ]]; then
        echo "✅ 完成口径 🟢 计数一致 (ARCHITECTURE=$ARCH_GREEN, ROADMAP=$ROADMAP_GREEN)"
    else
        echo "❌ 完成口径漂移: ARCHITECTURE 🟢 $ARCH_GREEN 项 vs ROADMAP $ROADMAP_GREEN 项"
        fail=1
    fi
else
    echo "❌ 完成口径计数提取失败: ARCHITECTURE=$ARCH_GREEN ROADMAP=$ROADMAP_GREEN"
    fail=1
fi

# 已移除的组件不得再被引用（H3 教训：framework-seata 删除后文档残留）
if grep -rn "framework-seata" README.md CONTEXT.md AGENTS.md docs/ 2>/dev/null | grep -v "已移除\|已删除\|removed\|移出"; then
    echo "❌ 发现已移除组件 framework-seata 的引用"
    fail=1
else
    echo "✅ 无 framework-seata 残留引用"
fi

if [[ $fail -ne 0 ]]; then
    echo ""
    echo "文档版本漂移检测失败，请校正 README/文档中的版本号。"
    exit 1
fi
echo ""
echo "全部版本一致。"
