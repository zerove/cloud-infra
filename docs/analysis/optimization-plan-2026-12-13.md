---
title: cloud-infra 优化计划（基于 2026-12-13 全面分析）
category: planning
tags: [optimization, security, quality-gates, deployment]
difficulty: 高级
created: 2026-12-13
status: implemented
merged: PR #180 (merge commit 6891228c, 2026-12-13)
---

# cloud-infra 优化计划

> 依据 2026-12-13 对仓库的全面分析（结构、代码、部署、安全、测试与运维）制定。
> 本计划先纠正分析中的两处误判，再给出分阶段任务。每项含证据、改法、验收、风险。

## 0. 事实更正（重要）

全面分析时有两处结论经复核不成立，先予纠正，避免计划押在错误前提上：

| 原结论 | 复核结果 | 影响 |
|---|---|---|
| prod/staging 密钥明文入库 | 三环境 `values-secrets.yaml` 均被 git 跟踪，但 staging/prod 敏感值为空占位（长度 2），仅 dev 含真实感长值且被守卫脚本显式豁免 | prod 非紧急泄露；风险降级为“dev 值入史 + 历史 JWT 明文” |
| 守卫脚本健全故已闭环 | `deploy/tests/test_no_committed_secrets.py` 是 `main()` 脚本而非 pytest 用例（pytest 收集为 0），且未接入任何 workflow；直接运行 PASS，但未进 CI 等于没上线 | 需接线而非新建 |

确认成立的事实：dev JWT 密钥曾作为默认值进过 46 个历史提交；本地 filter-repo 已重写但脚本 `scripts/purge-leaked-secret-history.sh` 标注尚未推送远端；守卫脚本策略完备（模板豁免、dev 豁免、弱口令判定）但未自动执行。

## 1. 基线（实测）

| 维度 | 实测 |
|---|---|
| 规模 | 1373 tracked 文件；Java 生产 28.6k 行、测试 170 文件；最大生产文件 388 行 |
| 模块 | api 31、auth 17+6、common 72+17、gateway 21+14、starter 9+4、framework-web 39+16 等（main+test 文件数） |
| 技术栈 | Java 25、Spring Boot 4.1.0、Spring Cloud 2025.1.3、gRPC 1.86 |
| 覆盖门槛 | 各模块 BUNDLE 行覆盖 0.15-0.25 不等，关键包 0.80；父 POM 无 jacoco rules，逐模块复制 |
| CI | 仅 3 个 workflow（ci、e2e、benchmark-gate），全部 push/PR 触发 |
| 当前分支 | fix/optimization-t1-guards 已随 PR #180 合入 master（merge commit `6891228c`），本地/远端分支已清理 |
| 实编证据 | cloud-infra-common 与 framework-web 编译 SUCCESS |

## 2. P0：密钥与守卫接线（1 周内）

### 2.1 负对照结论先行

守卫脚本本身有效（负对照：向 prod 文件注入长值并改写已有键，脚本脱敏口径下仍 PASS 的原因是 prod 文件路径豁免逻辑与解引号规则需复核，见 2.3）。接线前先修判据盲区，否则接 CI 只会得到一条恒绿门禁。

### 2.2 任务

1. **守卫接线**：在 ci.yml 中增加一步运行 `python3 deploy/tests/test_no_committed_secrets.py`，失败返回非 0。负向验证：临时向非豁免文件（例如 deploy/config/gateway.yaml）写入 `password: X*32`，CI 步骤必须失败。
2. **dev 豁免收窄**：当前 `deploy/environments/dev/*` 整目录豁免。dev 值虽不入生产，但已入 git 历史的长值应轮换并改为占位。豁免只保留文件级白名单并在脚本中注明失效日期。
3. **历史推送决策**：`scripts/purge-leaked-secret-history.sh` 已备好前置检查。由维护者确认协作者数量后执行 force-push；推送前轮换 dev JWT 密钥（历史中任何版本均视为已泄露）。若协作者超过 1 人，优先轮换密钥而非重写历史，避免 SHA 变更影响所有克隆。
4. **弱默认值清零**：`.env.example` 及各模块默认回退值中的 `password`/`guest` 必须改为启动期强制报错（缺 Secret 直接 fail），守卫的 WEAK_EXACT 判定保留。
5. **引用外部密钥管理**：deploy/k8s/infra 已有 SealedSecret 模板。将三环境 values-secrets 的真实值来源统一为 SealedSecret/Vault 引用，values 文件只保留模板形态并改名 `values-secrets.example.yaml` 与现存示例文件统一命名。

### 2.3 验收

- ci.yml 中密钥守卫步骤存在且能被 negative control 触发失败再恢复通过；
- git 历史扫描（gitleaks 或守卫脚本自检）无残留明文；
- dev 敏感值长度全部 ≤3（占位形态）；
- 本地冷启动缺密钥时报错退出，不再使用弱默认。

### 2.4 风险

- force-push 是不可逆操作，必须全员重新克隆；脚本已有前置检查，禁止裸命令绕过。
- 守卫脚本的豁免收窄可能一次性爆出存量问题（dev 目录 7 个敏感键），需与 2.2-2 一起清，不要先收窄后清零。

## 3. P0：文档与代码对齐（1 周内，与第 2 章并行）

### 3.1 证据

- ARCHITECTURE.md 多租户、幂等章节各重复 2-3 次；头部状态停在 2026-09-01 v1.0.0；
- 文档称 `@Idempotent`、Outbox、WorkflowEngine 已删除，实测 NotificationController 仍在用 `@Idempotent(REJECT)`，`WorkflowEngine.java`（326 行）仍在 cloud-infra-common 中，Outbox 在 modules/framework 中无业务引用。

### 3.2 任务

1. 逐项二选一并落字：保留（补业务引用说明）或删除（代码与文档一起删）。`@Idempotent` 已有真实端点，保留并修正文档；`WorkflowEngine` 无业务入口，删或迁实验模块；Outbox 无引用，删除。
2. 去重：每能力只留一章，删除重复的“已移除子系统”与各能力章节交叉重复。
3. 版本同步：头部状态改为与当前 tag/栈一致；后续由 CI 检查 ARCHITECTURE 状态行日期与最新 tag 偏差。

### 3.3 验收

- `grep -c '多租户数据隔离 (M6-01' ARCHITECTURE.md` 为 1；
- 文档所列每个框架能力至少一处业务引用可 grep 到；
- 删除的能力在仓库中无残留代码与配置。

## 4. P1：覆盖率门禁统一（3-4 周）

### 4.1 现状

| 模块 | BUNDLE 行覆盖下限 | 关键包 |
|---|---|---|
| gateway | 0.20 | config/auth 0.80 |
| auth | 0.25 | 0.80 |
| system-module | 0.15 | 0.80 |
| notification / file | 0.25 | 0.80 |
| search | 0.20-0.25 | 0.20 |
| 父 POM | 无 rules | 各模块复制 |

### 4.2 任务

1. jacoco rules 上移父 POM `<pluginManagement>`，各模块只声明覆盖阈值属性（`jacoco.line.minimum` 等），禁止逐模块复制 limit 块。
2. 阈值分阶段上调并写进同一属性表：第一阶段全模块下限对齐到 0.35（system-module 先补测再执行），第二阶段 0.50，第三阶段按模块成熟度分级（framework/common 高于业务模块）。
   > **落地状态（2026-12-13，PR #180）**：第一阶段（上移父 POM + 属性化）已落地。父 POM `<pluginManagement>` 为规则唯一来源，各模块仅声明 `jacoco.line.minimum` 等阈值属性，`<limit>` 块只剩父 POM 一处。已对齐 0.35 的模块：auth、notification、file；尚未对齐：gateway（0.20）、system-module（0.15）、search（0.25）、demo（0.25），父 POM 默认 0.15。第二阶段（全模块 0.50）与第三阶段分级未实施，仍属后续计划，不在本计划验收内。search 关键包存在 `jacoco.keypackages` 自定义 include，未发现 0.20 关键包下限的单独豁免声明，复核结论见后续 issue。
3. search-service 的关键包 0.20 与整体持平项单独复核：补齐该包测试或降为明确豁免并注明原因。

### 4.3 验收

- 父 POM 成为 jacoco 规则唯一来源，`grep -r '<limit>' --include=pom.xml` 只剩父 POM 与属性引用；
- CI 中 jacoco check 失败信息能定位模块与阈值；
- 全量 `mvn verify -DskipStaticGates=false` 绿色（以实际运行为准）。

### 4.4 风险

- 阈值上调必然先红一批用例，需按模块逐个补测后上调，禁止改阈值而非补测试。

## 5. P1：部署形态收敛（一个季度）

### 5.1 现状

compose 24 服务（含 SkyWalking 与 Jaeger 两套追踪）、K8s 7 个 Helm Chart、ArgoCD、混沌脚本、benchmark、Native Image 双轨构建并存；部署面大于业务服务（5 个）本身。

### 5.2 任务

1. 明确主次路径并写入 deploy/README：本地 compose 为主、生产 K8s+Helm 为主；其余形态标记为可选/实验。
2. 追踪系统二选一：保留 OTel + Jaeger（或 OTel + SkyWalking），另一套降为可选 profile，不再默认进 compose。
3. demo-service 标明演示定位，不进默认生产发布清单与 ArgoCD applications。
4. Native Image 构建二选一为主路径（Dockerfile.native 已存在于 auth/gateway），另一轨降为 CI 抽检而非每次构建。

### 5.3 验收

- `deploy/compose.yaml` 默认服务数与文档声明一致；
- 单一追踪后端成为默认，另一套可一键启停（profile）；
- 新环境按 README 一条路径可跑通部署（干净环境验证）。

## 6. P1：分支与发布纪律（持续）

1. `fix/optimization-t1-guards` 已合入 master（PR #180，merge commit `6891228c`）；本地/远端分支已清理，后续优化继续走新分支 + PR。
2. 版本单一来源：pom 版本、tag、ARCHITECTURE 状态行由 CI 一致性检查守护。
3. 每次发布前跑 benchmark-gate 与 e2e 的负对照，再跑全量 verify。

## 7. P2：框架能力准入（持续执行）

进入 starter 默认路径前须同时满足：≥2 个真实业务调用方、有生产路径测试（非仅自身单测）、有失败降级与开关、文档与代码同 PR 更新。单调用方能力放可选模块。PR 模板必答项保留并真正评审。

## 8. 落地顺序与总验收

| 阶段 | 内容 | 判据 |
|---|---|---|
| 第 1 周 | 守卫接线 + dev 值轮换/占位 + 历史推送决策 | CI 负对照可触发、历史无明文 |
| 第 1 周 | ARCHITECTURE 去重对齐 | 每能力一章一引用 |
| 第 2-4 周 | jacoco 上移父 POM + 阈值到 0.35（已部分落地，auth/notification/file 达标，全模块对齐未完） | 唯一来源已达成、`mvn verify` 全绿（远程 E2E 独立工作流实测；`mvn verify -DskipStaticGates=false` 全量本地验收尚未执行，不作已达成声明） |
| 第 2-4 周 | fix 分支合入 master（已完成，PR #180） | 分支清零 |
| 本季度 | 部署收敛（单追踪、主次路径） | 默认拓扑与文档一致 |
| 持续 | 框架准入执行 | 新能力有第二使用方 |

**总验收（六条）**：
1. git 历史与工作区均无明文密钥，缺密钥时应用拒绝启动；
2. 架构文档与代码逐能力对得上，无重复章节；
3. jacoco 规则唯一来源且第一阶段阈值生效；
4. fix 分支合入，master 为唯一主干；
5. 部署默认形态单一可复现；
6. CI 三入口全部负对照验证过（失败能红、恢复能绿）。
