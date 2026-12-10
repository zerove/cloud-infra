# 基准门禁触发条件缺陷: 无标签的 Dependabot 合并请求被误触发必红

Status: open
Priority: P3
Owner: 待定
Module: .github/workflows/benchmark-gate.yml
Depends: 无

## 现象（真实证据，2026-12-10，合并请求 #161）

合并请求 #161（仅升级 maven-compiler-plugin 3.13.0→3.16.0）必跑门禁
（单测集成、质量门禁、端到端验证、原生构建）全部通过，但
Benchmark Performance Gate 连续 4 次 failure，合并状态为 UNSTABLE。
该合并请求标签仅为 `dependencies, maven`，**无 `benchmark` 标签**。

## 根因（工作流触发条件，非代码）

`.github/workflows/benchmark-gate.yml:30`：

```yaml
if: contains(github.event.pull_request.labels.*.name, 'benchmark') || github.event.action == 'labeled'
```

第二个条件使**任何标签事件**都运行门禁（含 Dependabot 自动打的
`dependencies` 标签）。门禁运行时在无 Redis 的 runner 上拉起网关并以
`/management/health` 就绪检查判定，必然 90 秒超时失败：

```text
启动时间: 90997ms (就绪: false)
❌ 服务未就绪, 日志: /tmp/benchmark-gateway.log
```

产物佐证：`benchmark-results/latencies.log` 为空、无 `benchmark-report.md`，
与"就绪检查未过、套件在报告生成前退出"一致。本次失败与编译器插件版本无关。

## 处置

- #161 已于 2026-12-10 直接合并（合并提交 `7575155c`），合并请求内附说明评论
- 本缺陷登记为待修项：修复需改工作流触发条件（去掉裸 `labeled` 或限定标签名），
  并加守护（例如对无 benchmark 标签的 Dependabot 合并请求断言该作业被跳过）
- 改工作流属持续集成配置变更，须单独成拉取请求评审，不与业务改动混做
