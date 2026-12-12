# Project Context: cloud-infra

## 🌟 Overview
`cloud-infra` is a comprehensive cloud infrastructure platform designed to provide a standardized, reusable foundation for microservices. It eliminates the need for each new service to reinvent core infrastructure concerns, ensuring consistency in monitoring, security, communication, and data access across the entire ecosystem.

## 🏗️ Architecture
The project follows a modular architecture to decouple core infrastructure capabilities from specific business logic.

### 1. Layered Structure
*   **`cloud-infra-api`**: Centralized API definitions and contracts (Feign clients, DTOs).
*   **`cloud-infra-auth`**: Specialized identity and access management service (JWT, login, captcha).
*   **`cloud-infra-gateway`**: The entry point for all external traffic, handling routing, authentication propagation, and cross-cutting concerns.
*   **`cloud-infra-common`**: The base layer providing centralized dependency management and shared utilities.
*   **`cloud-infra-framework`**: The core "engine" of the platform. It provides a set of standardized starter modules:
    *   `framework-web`: Standardized web capabilities, global exception handling, logging aspects.
    *   `framework-mybatis`: Standardized data access patterns, audit log, outbox.
    *   `framework-redis`: Standardized caching, multi-level cache, distributed locking.
    *   `framework-security`: Unified security and authorization logic (HeaderAuthenticationFilter, PermissionService).
    *   `framework-tracing`: Distributed tracing for request observability (OTel, Zipkin).
*   **`cloud-infra-starter`**: Auto-configuration aggregation (tenant, platform capabilities).
*   **`cloud-infra-modules`**: Business-specific services built on top of the framework:
    *   `system-module`: Core system management (users, roles, permissions, config, dict).
    *   `file-service`: Object storage abstraction and file management.
    *   `notification-service`: Distributed message push and notification delivery.
    *   `search-service`: Elasticsearch-based high-performance search.
*   ~~**`cloud-infra-codegen`**~~ (2026-08 新增, **2026-10 清理移除**): 历史可选代码生成工具，零业务引用，已从仓库删除。

### 2. Key Technical Decisions
*   **Configuration Management**: Uses **Nacos** for centralized configuration. Shared configurations (e.g., `actuator-config.yaml`) are used to ensure consistency across services.
*   **Observability**:
    *   **Actuator**: Every service exposes a management port (**9301**) with a standardized path (`/management`).
    *   **Metrics**: Integrated **Micrometer Prometheus** for standardized metrics collection.
    *   **Tracing**: **OpenTelemetry** via OTLP to collector (`otel-collector:4318`), configurable sampling rate (`TRACE_SAMPLING_PROBABILITY`).
*   **Communication**: Event-driven via **RabbitMQ** (Spring Cloud Stream removed from common). Services use `@RabbitListener` with concurrency tuning.
*   **Security**: Gateway validates JWT and propagates identity via headers (`X-User-Id`, `X-User-Name`). Downstream services use `@PreAuthorize` with `@ss.hasPermi`.
*   **Virtual Threads**: Enabled globally (`spring.threads.virtual.enabled=true`), ZGC for microsecond pause.
*   **Dependency Flow**: `common` → `framework` (optional `api`) → `modules/auth/gateway`.

## 🛠️ Tech Stack
*   **Language**: Java 25 (Virtual Threads)
*   **Framework**: Spring Boot 4.1.0, Spring Cloud 2025.1.2
*   **Config**: Nacos 3.x
*   **Observability**: Spring Boot Actuator, Micrometer, Prometheus, OpenTelemetry, Zipkin
*   **Messaging**: RabbitMQ (direct consumer)
*   **Database/Cache**: PostgreSQL 16, Redis 7.2, MyBatis Plus 3.5.17
*   **Container**: Podman, Kind, Helm

## 📖 How to Use This Repository
Developers should start by looking at the `docs/superpowers` directory for specific implementation plans and designs before modifying core framework components.

## ✅ Recent Optimizations (2026-08)
*   Security hardening: removed all hardcoded secrets, JWT weak key blacklist, management endpoint convergence.
*   Architecture: framework-security optional api, removed spring-cloud-stream from common.
*   Performance: KEYS→SCAN, N+1 fixes, pagination LIMIT, RabbitListener concurrency, Feign timeouts, ZGC+512m.
*   Quality: @Transactional rollbackFor, Feign out of transactions, idempotent consumers, DLQ config, StreamingResponseBody.
*   Deployment: compose restart/healthcheck, Helm PDB, prometheus port 9301, dirty file cleanup.
*   Shared config: actuator-config.yaml with OTLP 4318, TRACE_SAMPLING_PROBABILITY, feign timeouts.

## ✅ Recent Optimizations (2026-09) — v1.0.0 候选
*   **P0-3b 端到端 401 验证** (commit 370dcd1 + ae06566): JWT blacklist 在直连业务模块场景下实测返回 HTTP 401 (含 X-Blacklist-Jti 响应头).
*   **Caffeine ClassLoader 死锁修复** (commit ef0d69d): cloud-system 内存 768m→2g + JAVA_OPTS 加 `--enable-native-access=ALL-UNNAMED`, 解决 Spring Boot 4.1 + Caffeine 3.x + JDK 25 ClassLoader 死锁.
*   ~~**cloud-infra-codegen 模块**~~ (commit b9a2a84..1359496, 历史): 曾作为可选工具存在；**2026-10 清理中已从仓库移除**（零业务引用）。
*   **M5-04b SQL 模板 PG 化** (commit 8b6b6de): MySQL 语法 → PostgreSQL 16 风格 (BIGSERIAL / COMMENT ON / IF NOT EXISTS).
*   **M5-04c 模板增强** (commit 0ef0005): VO 加 @Schema 注解, UpdateDTO @Size 256→255.
*   **M5-05 FlywayDdlParser 端到端** (commit 2ff8d50): 15 表自动解析 + 智能识别 @TableLogic + SMALLINT/VARCHAR(N)/UNIQUE/DEFAULT.
*   **M5-03 业务告警指标 AOP 化** (commit 8430811): @BusinessMetric 注解 + AOP 切面, Counter 按需注册, 11 告警规则中 2 条业务类 (`auth_login_attempts_total` + `file_upload_failures_total`) 真正落地.

## ✅ Recent Optimizations (2026-09) — M6-01 多租户数据隔离
*   **M6-01 Phase A 基础设施** (commit db90f52): V14 migration (9 张业务表加 tenant_id 列 + 11 索引) + `@TenantFilter` 注解 + `TenantSqlInterceptor` 自动拦截器 + 12 单元测试.
*   **M6-01 Phase B 业务回填** (commit 1698a7e): 9 个核心 Mapper 加类级 `@TenantFilter` (SysPost/User/Dept/Role/Menu/Permission/File/Notification/Preference) + file-service schema.sql 同步.
*   **M6-01 Phase C Gateway 集成** (commit pending): `SecurityFilter.propagateTenantHeader` 透传 `X-Tenant-Id` (含防御性 [a-zA-Z0-9\-_] 校验) + `TenantContextFilterTest` 9 个端到端测试覆盖 header/query/requireTenant/finally 清理.
*   **架构影响**: 业务 Mapper 加类级注解即可启用多租户, 零业务侵入. interceptor 链顺序 Pagination → Tenant → DataScope, 串联而非覆盖.
*   **测试矩阵**: common (14) + framework-mybatis (16) + system-module (77) + file-service (36) + notification-service (13) = 156 测试通过 (Phase A/B/C 合计 +9).

## ⚠️ 使用状态复核 (2026-09-29)

下列 M6-02/03/04/05 各段落描述的是**已实现的代码**, 不代表已交付能力。
2026-09-29 按“业务模块引用数”复核后, 除 M6-01 多租户 (9 个 Mapper) 与
M6-02 幂等 (仅 `AuthController.register` 1 处) 外, **业务引用均为 0**。

各段的“测试矩阵: N 测试通过”只说明组件能自我运转, **不构成交付证据**。
完整复核与削减决策见 `.scratch/2026-q3-roadmap/issues/27-framework-admission-and-cuts.md`。

## ⚪ Recent Optimizations (2026-09) — M6-02 统一幂等框架（业务引用 1 处）
*   **双模式幂等注解** (commit 1945dd4): `@Idempotent.Mode` 加 REJECT (防抖, 默认) + REPLAY (返回首次结果, PRD 核心要求); `keyHeader` 默认 `Idempotency-Key` (RFC 草案, 兼容 X-Request-Token).
*   **Redis JSON 响应缓存**: `IdempotencyEntry` POJO + `IdempotencyStore` 三 key 设计 (`lock`/`status`/`response`), IN_FLIGHT/COMPLETED 状态机, Redis 异常自动降级.
*   **IdempotentAspect 重写**: `@Around` 包裹, REJECT 模式 SET NX EX 抛异常, REPLAY 模式读缓存命中即返回, 业务异常 releaseLock 不缓存.
*   **Testcontainers 集成测试**: `IdempotencyStoreIT` 5 测试真实 Redis 7-alpine (SET NX 互斥 + JSON 往返 + 多 key 隔离).
*   **业务应用**: `AuthController.register` 改 REPLAY 模式 (24h TTL, 网络重试场景).
*   **测试矩阵**: framework-web 单测 30 + 集成 5 = 35 (新增 22), 全模块合计 **218 测试通过**.

## ⚪ Recent Optimizations (2026-09)
> 已处置: M6-03 Outbox 框架化（业务引用 0 处）。详见根 `ARCHITECTURE.md` 对应章节与 git history, 本文不再保留其实现细节。

## ⚪ Recent Optimizations (2026-09)
> 已处置: M6-04 业务编排引擎 Phase A（业务引用 0 处）。详见根 `ARCHITECTURE.md` 对应章节与 git history, 本文不再保留其实现细节。

## ⚪ Recent Optimizations (2026-09)
> 已处置: M6-04 业务编排引擎 Phase B（业务引用 0 处）。详见根 `ARCHITECTURE.md` 对应章节与 git history, 本文不再保留其实现细节。

## ⚪ Recent Optimizations (2026-09)
> 已处置: M6-04 业务编排引擎 Phase C（业务引用 0 处）。详见根 `ARCHITECTURE.md` 对应章节与 git history, 本文不再保留其实现细节。

## ⚪ Recent Optimizations (2026-09) — M6-05 OpenAPI 自动生成 Phase A（业务引用 0 处）
*   **@EnableOpenApi 注解** (commit pending): 业务模块加一行启用统一 OpenAPI 配置 (@Import 触发).
*   **OpenApiAutoConfiguration**: 装配统一 Info (title 从 spring.application.name 推断 "Cloud-Infra Module") + JWT Bearer security scheme + 默认 server URL + Contact/License 元数据.
*   **非破坏**: 业务模块未加注解时 springdoc 默认行为不变 (沿用 spring.application.name). 现有 system SwaggerConfig 不影响 (向后兼容).
*   **framework-web optional swagger 依赖**: springdoc-openapi 作为可选依赖, 业务模块按需引入.
*   **测试**: OpenApiAutoConfigurationTest 6 测试 (title 推断 + auth 模块 + JWT Bearer + server URL + Contact/License + SecurityRequirement).
*   **测试矩阵**: framework-web 39 单测 (新增 6 + 原 33), 全模块合计 **251 测试通过**.

## ⚪ Recent Optimizations (2026-09) — M6-06 业务告警 Dashboard（6 panel 仅 2 个指标有产生点）
*   **business dashboard 新增** (commit pending): `deploy/monitoring/grafana/dashboards/cloud-infra-business.json` 6 panels 专用于 @BusinessMetric 业务指标.
*   **panel 设计 (RED/USE 指标)**:
  1. 登录尝试速率 (按 success/failure 分组, timeseries)
  2. 登录失败率 (stat 阈值 green<5% / yellow 5-15% / red>15%)
  3. 文件上传失败速率 (按 reason 分组, timeseries)
  4. 业务告警实时状态 (Firing Alerts 表格)
  5. 登录尝试吞吐量 (按小时, bargauge)
  6. 文件上传吞吐量 (按小时, bargauge)
*   **PromQL 示例**:
  - `sum by (result) (rate(auth_login_attempts_total[5m]))`
  - `sum(rate(auth_login_attempts_total{result="failure"}[5m])) / clamp_min(sum(rate(auth_login_attempts_total[5m])), 1)`
  - `ALERTS{alertstate="firing", alertgroup=~".*(LoginFailure|FileUpload).*"}`
*   **测试**: 手动验证 JSON 合法 (6 panels, title="Cloud-Infra 业务告警", tags=[cloud-infra, business, M6-06]).
*   **M6 路线图完成 (6/6)**: M6-01/02/03/04/05/06 全部实施完成.

## ✅ Recent Optimizations (2026-09) — M7-01 SkyWalking 默认开启
*   **6 Dockerfile 取消注释** (commit pending): 移除 `# SW_AGENT_ENABLED=true` 注释, 改为 `ENV SW_AGENT_ENABLED=true` 直接启用. 覆盖 gateway/auth/system/notification/search/file 6 个业务模块.
*   **compose.yaml 业务模块 SW 配置** (commit pending): 6 个 full profile 业务模块 service 加 `SW_AGENT_ENABLED: "true"` + `SW_AGENT_OAP: cloud-skywalking-oap:11800` 环境变量, depends_on 加 `cloud-skywalking-oap: condition: service_started`.
*   **agent-entrypoint.sh 已就位**: 检测 SW_AGENT_ENABLED 自动挂载字节码增强 (无需重写).
*   **非破坏**: dev/local 启动时可通过 `.env` 设 `SW_AGENT_ENABLED=false` 关闭 (默认开启, 需显式关闭).
*   **测试**: YAML 语法验证 OK (23 services, 6 个 SW 依赖).