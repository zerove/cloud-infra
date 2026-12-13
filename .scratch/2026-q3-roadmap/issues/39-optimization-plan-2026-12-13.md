# 优化计划 2026-12-13 落地对账 (源自 docs/analysis/optimization-plan-2026-12-13.md)

Status: closed (implemented, PR #180 merged 2026-12-13)
Priority: P0
Depends: 无

## 结论

优化计划已随 PR #180 合入 master (merge commit `6891228c`), 远程 CI `49099674785` 与 E2E `49099674783` 均 `RUN_OK` 全绿后合并。本 issue 只做状态对账, 不承载新代码。

已落地项 (逐条对计划验收):

- 密钥守卫接线进 CI 且负向对照可触发失败 (计划 2.2-1/2.3)
- dev 豁免收窄、弱默认清零、模板留空并配对同步轮换 (计划 2.2-2/2.2-4)
- WorkflowEngine 整删、Outbox 已删确认、`@Idempotent(REJECT)` 文档对齐 (计划 3.2)
- JaCoCo 规则上移父 POM 唯一来源 (计划 4.2-1): 父 POM `<pluginManagement>` 为唯一来源, 各模块只声明阈值属性; 第一阶段 0.35 仅 auth/notification/file 达标, 全模块对齐与第二阶段 0.50 未完, 属后续计划 (见优化计划 4.2 节落地注记)
- 部署收敛: compose 单追踪后端 SkyWalking 默认、Jaeger 降 profile、demo-service 演示定位 (计划 5.2)
- fix 分支合入 master 且分支清零 (计划第 6 章)

未在本计划验收内 / 后续项:

- JaCoCo 第二阶段 (全模块 0.50) 与第三阶段分级
- `mvn verify -DskipStaticGates=false` 全量本地验收尚未执行 (远程 E2E 为独立工作流证据, 不等同全量 verify)
- 历史推送 (filter-repo force-push) 决策未执行, 仍按计划 2.2-3 由维护者确认协作者数量后决定

## 关联

- 计划原文: `docs/analysis/optimization-plan-2026-12-13.md` (status: implemented)
- 合并: PR #180, merge commit `6891228c`
- 远程证据: CI run `49099674785` success, E2E run `49099674783` success (含 OAP 五级探针 S1-S5 全过, M7-01 升格 🟢)
