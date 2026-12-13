# 架构定义 (ARCHITECTURE.md)

> **当前状态**: v1.0.0 (2026-09-01, 已发布) 以来持续演进；commit 基线见 `git log -1`，不再在本文档头钉死
> **栈版本**: JDK 25 / Spring Boot 4.1.0（根 `pom.xml` `<spring-boot.version>`）/ PostgreSQL 16 / Elasticsearch 9.0.3
> **完成口径**: 完成 = 被业务使用（`AGENTS.md`）；M6/M7 共 12 项中 🟢 3 项（M6-01 多租户、M6-02 幂等 REJECT、M7-01 SkyWalking，2026-12-13 五级探针远程 E2E 全过升格），余为 ⚪/⚠️/⛔
> **git tag**: 最新发布 tag `v1.0.0`（2026-09-02）；`v1.0.1-rc1`（2026-09-30）为预发布，勿当生产基线（`git tag --sort=-creatordate` 为准）

## 📐 分层结构 (Layering)
- **API Layer**: 
    - `cloud-infra-api`: 定义全平台共享的 Feign 客户端接口及 DTO，作为服务间契约。
    - `Controller`: 各模块入口，负责请求接收、参数校验及响应封装。
- **Service Layer**: 
    - `Service` 接口与 `ServiceImpl` 实现：承载核心业务逻辑、事务控制及跨模块协同。
- **Data Access Layer**: 
    - `Mapper/Repository`: 基于 MyBatis-Plus (PostgreSQL) 或 Elasticsearch 实现数据持久化与查询。
    - `Infrastructure`: 封装 Redis 缓存策略、RabbitMQ 消息生产/消费。

## 🔗 模块依赖图 (Dependency Graph)
- `cloud-infra-modules` $\rightarrow$ `cloud-infra-starter` (原因: 框架层能力经 starter **传递**引入)
- `cloud-infra-modules` $\rightarrow$ `cloud-infra-common` (原因: 依赖通用工具类及全局异常定义)
- `cloud-infra-modules` $\rightarrow$ `cloud-infra-api` (原因: 调用其他服务的 Feign 接口)
- 网关**不依赖** auth 模块: `cloud-infra-gateway/pom.xml` 只有 `cloud-infra-api` 与 `framework-security`。
  Token 校验由网关本地完成 (HMAC + Redis 会话), 无服务间调用

> **2026-10-13 更正与白盒化设计说明**: 本文档原写 `cloud-infra-modules → cloud-infra-framework`（直接依赖）。
> 实测(pom 逐个反查)是**无任何模块直接依赖任何 `framework-*` 模块**, 全部经
> `cloud-infra-starter` 传递:
> `starter → common + framework-{security,web,mybatis,redis,tracing}`。
> 
> **Starter 聚合的 6 大核心框架能力矩阵**：
> 1. `cloud-infra-common`: 核心工具与全局异常
> 2. `framework-security`: 鉴权与安全上下文 (`@PreAuthorize`, `HeaderAuthenticationFilter`)
> 3. `framework-web`: Web 底座、全局响应 `Result<T>`、虚拟线程适配
> 4. `framework-mybatis`: MyBatis-Plus、多租户拦截器 (`TenantSqlInterceptor`)、数据权限
> 5. `framework-redis`: Redis 缓存策略与分布式锁
> 6. `framework-tracing`: OpenTelemetry 链路追踪 (`X-Trace-Id`)
> 
> **架构影响**: 虽然简化了业务服务的 pom 编写，但隐式传递使开发者不易直接察觉其引入的切面与拦截器链。编写服务或排查问题时，应以此 starter 聚合矩阵为白盒依据。

## ⛔ 已移除的子系统 (2026-10-13)

以下四个子系统曾在此详述, 现已**从代码库删除**。它们共同的失败模式是:
**有完整实现与自测, 但零业务引用** —— 即"能力存在 ≠ 能力在运行"。

| 子系统 | 原规模 | 移除依据 |
| :-- | :-- | :-- |
| `cloud-infra-codegen` | 2,464 行 main | 零生产引用; 仅 `sys_post` 一表验证过 |
| Outbox 框架 | ~767 行 | 零使用方; notification 已在自身表上实现等价语义；框架代码已删，V21 迁移删除 `outbox_event` 表 |

删除而非冻结的理由: **无消费者且无维护者的代码, 其正确状态是删除** ——
"保留但暂停投入"只是更贵的删除, 且会持续误导后来者以为它可用。

框架准入原则见 `AGENTS.md`「框架能力准入原则」; PR 模板已加"第二个使用方"必答项。

## 🏢 多租户数据隔离 (M6-01)

**状态**: 🟢 已交付（被业务使用）。判据与证据见下；全文只留这一章。

**链路**: 客户端 → Gateway 安全过滤器透传租户 → 业务 `TenantContextFilter`（order -110，先于身份过滤器）→ `TenantContext` → `TenantSqlInterceptor` → SQL `WHERE tenant_id = ?`

- **业务证据**: `cloud-infra-modules` 主代码 21 处类级 `@TenantFilter`、16 个文件（system 9 个 Mapper/Service、notification 4 个、file 1 个等）；`deploy/config/{system-module,file-service,notification-service}.yaml` 三处 `tenant.enabled=true`
- **Schema**: V14 migration 引入 `tenant_id` 与索引
- **拦截器链顺序**: Pagination → Tenant → DataScope（串联而非覆盖）
- **零业务侵入**: 业务 Mapper 加类级 `@TenantFilter` 即可，无需改 SQL
- **网关防御**: 透传租户头时校验字符集与长度，阻断注入与过长请求

## 🔁 统一幂等框架 (M6-02)

**状态**: 🟢 已交付（仅 REJECT 一处真实应用升格；REPLAY 无业务应用，不计入完成）。实现代码不在本泳道改动范围。

**链路**: 客户端 → Controller（`@Idempotent`）→ `IdempotentAspect` → `IdempotencyStore` → Redis

- **双模式**: REJECT（默认，防抖，窗口内重复提交被拒）+ REPLAY（返回首次结果，需客户端显式幂等键）
- **幂等键要求**: REJECT 可回退 `userId + URI + body digest`；**REPLAY 必须由客户端显式提供 key**（`Idempotency-Key`/`X-Request-Token`），否则切面直通。自动键无法区分网络重试与用户重复提交，后者会拿到旧响应形成假成功
- **业务证据**: `NotificationController.send` 的 `@Idempotent(mode=REJECT)` 一处真实应用（`cloud-infra-modules/notification-service` 主代码可 grep）；`deploy/config/notification-service.yaml` 开关 `cloud-infra.idempotent.enabled=true`；守护测试 `NotificationSendIdempotentWiringTest` + 端到端 `NotificationSendIdempotentTriggerIT`（删注解负向对照变红）
- **历史更正**: `AuthController.register` 的 REPLAY 应用已于 2026-09-29 移除（用户名唯一约束兜底且无客户端键，会假成功），旧文档「register 用 REPLAY」表述作废

## 📨 Outbox 框架化 (M6-03)

**状态**: ⛔ 已处置（框架代码已删除，无业务引用）。本章只留处置结论，不再描述已不存在的链路。

- **删除证据**: 全仓主代码无 `@EnableOutbox`/`@PublishOutbox`/`OutboxEventPublisher` 引用；V21 迁移删除 `outbox_event` 表；V2 建表迁移保留为历史（Flyway 校验和不可改）
- **语义承接**: `notification-service` 用自身通知行的派发状态字段 + 恢复任务实现等价发件箱语义（见 `NotificationDispatchRecoveryTask` 类注释「为何不引入 Outbox 框架」），不是 Outbox 框架残留，勿据名误删
- **残留注释**: starter 两处 javadoc/注释提及 Outbox 为历史处置说明，非代码引用

## 🔀 业务编排引擎 (M6-04)

**状态**: ⛔ 本轮删除（零业务入口）。删除清单见交付报告：`cloud-infra-common/core/workflow/` 6 个主文件 + 1 个测试、`framework-web` 的 `WorkflowStepHandler`/`WorkflowStepHandlerRegistry`/`WorkflowEngineAutoConfiguration` 3 个主文件 + 2 个测试。`framework-web` 的 `AutoConfiguration.imports` 未登记过该自动配置（其传播靠组件扫描 + `@ConditionalOnBean`），删除时不改 imports。

- **删除依据**: `cloud-infra-modules`/`cloud-infra-auth`/`cloud-infra-gateway`/`cloud-infra-api` 主代码对 `WorkflowEngine`/`WorkflowStepHandler` 引用为 0（grep 计数为据）
- **复活条件**: 出现第二个真实业务用例时，先有业务场景再抽象（`AGENTS.md` 框架准入原则），不得直接恢复本章链路图

## ⚡ 关键设计决策 (ADR - Architecture Decision Records)
- **决策 1**: 采用 **JDK 25 虚拟线程** $\rightarrow$ [理由: 消除传统线程池瓶颈，实现极高并发下的轻量级阻塞，提升吞吐量]
- **决策 2**: 启用 **G1GC** (堆 256m) $\rightarrow$ [理由: 小堆下 G1GC 兼顾吞吐与开销; Generational ZGC 曾被多处文档声称, 但运行态从未采用 —— 其唯一出处是一个自陈"已失效"的根 Dockerfile, 已于 2026-10-17 删除]
- **决策 3**: 采用 **Nacos** 作为配置/注册中心 $\rightarrow$ [理由: 实现动态配置秒级生效，简化微服务治理]
- **决策 4**: 部分模块（Gateway/Auth）构建 **Native Image** $\rightarrow$ [理由: 极速启动与极低内存占用，优化 K8s 弹性伸缩]

## 🔒 边界与契约 (Boundaries & Contracts)
- **内部通信**: 
    - 同步：使用 OpenFeign 遵循 REST 规范。
    - 异步：使用 RabbitMQ 实现服务间解耦。
- **外部接口**: 
    - 统一采用 RESTful 风格，返回格式为 `Result<T>` 统一响应体。
    - 身份信息通过 `X-User-Id` 等自定义 Header 在网关与下游服务间传递。
