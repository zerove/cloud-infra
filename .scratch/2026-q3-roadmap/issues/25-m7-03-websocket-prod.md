# M7-03: WebSocket 生产化 (TLS + 心跳 + 鉴权)

Status: in progress (2026-09-18，TLS 隔离组件集成验证完成，生产入口验收待补)
**2026-12-10 决策 A / 进展更新**：**不新建 WebSocket nginx 第二路**——以网关直连 TLS 通道为生产唯一入口（网关经 `IdentityRequestWrapper` 透传鉴权头、心跳保活）。本事项其余生产化验收（浏览器兼容等）保留在 backlog，不因此关闭；此处仅登记「nginx 第二路不建」这一决策，防止后人重提。
Priority: P1
Owner: AI Agent
Module: cloud-infra-modules/notification-service
Depends: 无

## 背景 (PRD M7-03)

> WebSocket 生产化 (TLS + 心跳 + 鉴权).

## Phase B 鉴权改造精确阻塞分析 (2026-09-05 12:11 实测)

JSR-356 `Configurator.modifyHandshake(sec, request, response)` 签名使用 `jakarta.websocket.HandshakeResponse`, 但 `jakarta.websocket-api 2.2.0` jar 中**只暴露 `HandshakeRequest`**, `HandshakeResponse` 缺失. 实测:

```
jakarta.websocket-api 2.2.0 内:
  - jakarta/websocket/server/HandshakeRequest.class  (✅ 存在)
  - jakarta/websocket/HandshakeResponse.class  (❌ 缺失, 需 jakarta.websocket-api 2.3+)
  - ServerEndpointConfig$Configurator.modifyHandshake 3 参 (编译失败)
```

tyrus-core 2.2.0 内部 `TyrusServerEndpointConfigurator` 实现了完整 3 参 modifyHandshake, 但 tyrus-core 是 **runtime scope**, 业务代码不能直接引用.

**3 种解决路径 (后续 session 选型)**:

### 方案 A: 升级 jakarta.websocket-api 到 2.3+ (推荐)

- 检查 Maven 仓库最新 jakarta.websocket-api 版本
- 修改 `cloud-infra-modules/notification-service/pom.xml` 加 `jakarta.websocket:jakarta.websocket-api:2.3.0+` compile scope
- 业务代码可直接 import `jakarta.websocket.HandshakeResponse`
- 风险: 需 spring-boot-starter-websocket 兼容该版本

### 方案 B: 用 spring 的 HandshakeInterceptor (不同包)

- `org.springframework.web.socket.server.HandshakeInterceptor` (Spring 包装, 非 JSR-356)
- 与 spring-websocket 集成, 但**仅对 spring WebSocketHandler 生效, 不可用于 `@ServerEndpoint` 注解模式**
- 现有架构走 JSR-356 `@ServerEndpoint`, 改造量大

### 方案 C: 自定义 Servlet Filter 拦截 Upgrade 请求

- 拦截 HTTP `Upgrade: websocket` 握手请求
- 校验 X-User-Id 头 + 写 session 属性
- 通过 `HttpServletRequest.getSession()` 间接传值
- 风险: Filter 链与 WebSocket 握手时序难对齐

## 3 方案选型结果 (2026-09-06 Phase A 实施选定)

### 选定: 方案 C 变体 (Filter + Configurator 协同)

实施路径:
1. **`WebSocketAuthFilter`** (Servlet Filter, OncePerRequestFilter): 拦截 `/notification/ws` Upgrade 请求, 校验 `X-User-Id` header, 通过则写入 HttpSession 属性, 缺失则 401
2. **`WebSocketAuthConfigurator`** (JSR-356): modifyHandshake 阶段从 HttpSession 反射读取 userId, 注入 session.getUserProperties()
3. **`NotificationWebSocketHandler`**: 移除 URL 中的 userId, 改为 `@ServerEndpoint("/notification/ws")`, @OnOpen 从 userProperties 读取, 缺失则关闭连接
4. **`NotificationSecurityConfig`**: `/notification/ws/**` 仍 permitAll (浏览器 WS 不带 Header, 由 Filter + Configurator 鉴权)

**为何选 C 变体而非 A**:
- 方案 A 需 `jakarta.websocket-api 2.3+` 暴露 `HandshakeResponse` 3 参签名
- 阿里云 maven 镜像无该版本, 编译失败
- 方案 C 不依赖 API 升级, 反射 HttpSession 解耦 (后续 jakarta.websocket-api 2.3+ 可用时, 可移除 Filter, 改为 Configurator 直接读 Header)

**测试**: 7/7 通过
- `WebSocketAuthFilterTest` (5): 非 Upgrade 放行 / 缺 X-User-Id 401 / 合法 X-User-Id 写 session / 空字符串 401 / 非 WS 路径不过滤
- `WebSocketAuthConfiguratorTest` (2): 常量正确 / 可实例化

**commit**: `6c20099 feat(m7-03): WebSocket 鉴权 Header 化 + Configurator + Filter 7 测试`

## 现状盘点 (2026-09-05)

| 模块 | 文件 | 状态 | 备注 |
|---|---|---|---|
| notification-service | `spring-boot-starter-websocket` | ✅ 依赖 | spring-boot-starter-websocket 3.5.x |
| notification-service | `WebSocketConfig` | ✅ 完整 | JSR-356 ServerEndpointExporter (自动扫描 @ServerEndpoint) |
| notification-service | `NotificationWebSocketHandler` | ✅ 完整 | `@ServerEndpoint("/notification/ws/{userId}")` |
| notification-service | `NotificationServiceImpl` | ✅ 集成 | 事务提交后 pushToUser 实时推送 |
| notification-service | `NotificationSecurityConfig` | ✅ 完整 | `/notification/ws/**` permitAll |
| notification-service | `MetricsBinder` | ✅ 完整 | WS 指标桥接 |
| notification-service | `tyrus-core` | ✅ 依赖 | 2.2.0 (runtime scope) |
| **TLS (wss://)** | 未配 | ❌ **缺失** | 需 HTTPS 配置 + 证书 |
| **心跳 (heartbeat)** | **已实现** (onMessage 'ping' → 'pong' JSON) | ✅ | 文本 ping-pong |
| **鉴权 (X-User-Id)** | userId 在 URL (可伪造) | ❌ **安全风险** | 应从 SecurityContext 提取, 不信任 URL |
| **容器配置** | 64KB/30min | ✅ 完整 | text 64KB, idle 30min |

## 验收标准 (PRD)

> M7-03: WebSocket 生产化 (TLS + 心跳 + 鉴权)

需补 3 项核心能力:
1. **TLS (wss://)**: HTTPS 终止 (生产环境)
2. **心跳**: 客户端 ping, server pong, 超时断开
3. **鉴权**: 信任 X-User-Id header (而非 URL)

## 实施阶段 (估时 3d)

### Phase A: 心跳 + 鉴权 (1.5d)

1. **新增 `WebSocketAuthInterceptor`**: 拦截握手请求, 提取 X-User-Id header 注入 SecurityContext
2. **`NotificationWebSocketHandler` 加 ping/pong 处理**: `onPing` / `onPong` 实现
3. **配置 `server.servlet.session.timeout`**: WebSocket idle 30min

### Phase B: TLS (1d)

1. **HTTPS 证书生成** (自签 or Let's Encrypt)
2. **Nginx 反向代理 wss://**: 终止 TLS, 转发 ws://
3. **`application-prod.yml`**: `server.ssl.*` 配置

### Phase C: 测试 + 文档 (0.5d)

1. **WebSocketAuthInterceptorTest**: 验证 X-User-Id 提取 + 拒绝无 X-User-Id
2. **心跳测试**: client ping 验证 server 在 10s 内 pong
3. **文档**: ARCHITECTURE.md 加 WebSocket TLS 章节

## 关键设计

### 鉴权改造

```java
// 当前: userId 从 URL 提取 (不可信)
@ServerEndpoint("/notification/ws/{userId}")
public class NotificationWebSocketHandler {
    public void onOpen(Session session, @PathParam("userId") String userId) {
        // 信任 URL → 安全隐患
    }
}

// 改造: userId 从 SecurityContext 提取 (HeaderAuthenticationFilter 已验证签名)
@ServerEndpoint("/notification/ws")
public class NotificationWebSocketHandler {
    public void onOpen(Session session) {
        String userId = SecurityContext.getUserId();  // 来自 X-User-Id header
    }
}
```

### 心跳 (RFC 6455)

```java
@Override
public void onPing(Session session, ByteBuffer message) {
    // RFC 6455 自动 pong, 只需在配置启用
    // application.yml: server.servlet.session.timeout=30m
    // WebSocket container 自动处理 ping → pong
}
```

## 进度

- [x] **2026-09-05 03:11**: kickoff + infra survey (本 issue)
- [x] **2026-09-05 12:11**: 精确化 Phase B 阻塞分析 (3 方案: A 升级 jakarta.websocket-api 2.3+ / B spring HandshakeInterceptor / C Servlet Filter), 推荐方案 A
- [x] **2026-09-06 09:38**: Phase A 完成 - 采用方案 C 变体 (Filter + Configurator 协同), 7/7 测试通过, commit 6c20099
- [x] Phase B: 直接 TLS 配置、无默认密码的证书脚本、可选编排覆盖文件。Nginx 方案尚未运行时验证。
- [x] Phase C 组件集成测试：2026-09-18 通知模块 20 项通过。真实 TLS 1.2/1.3 握手、缺头 401、心跳、推送、连接清理、证书拒绝覆盖和无效密码。
- [ ] 生产入口验收：可信网关身份校验、浏览器升级、完整安全过滤链、容器证书挂载和管理健康检查。不能用隔离组件测试替代。

## ✅ 2026-09-29 已修复: WebSocket 身份信任模型与 HTTP 侧对齐

### 修复前的实测证据

用真实 TLS 端点 + 真实 WebSocket 客户端实测当前信任模型
（`WebSocketIdentityTrustIT`，记录的是**修复前**行为）：

| 场景 | 实测结果 |
|---|---|
| 不带 `X-User-Id` | 被拒（`WebSocketHandshakeException`） ✅ 已实现 |
| 携带任意 `X-User-Id: 999999`、**无任何网关签名** | **连接成功** ❌ 缺口 |

**问题**：`WebSocketAuthFilter` 只校验 `X-User-Id` 是否**存在**，不校验其是否真由
网关注入。而 HTTP 侧的对应机制（`SystemSecurityConfig.internalCallMatcher` 与
`HeaderAuthenticationFilter.isTrustedInternalRequest`）会用 `InternalCallCrypto` 校验
HMAC 签名。两处信任模型不一致。

核实后发现这不是设计选择而是**实现遗漏**：网关 `SecurityFilter` 早已为所有经其转发的
请求注入签名（其注释写明“下游统一验签通过才信任身份头，内网直连无有效签名即被拒”），
`/notification/**` 路由也覆盖 WS 路径 —— 只是 notification 侧没有接上验签。

### 暴露面（已逐项核实）

| 部署方式 | 暴露面 | 修复前可利用性 |
|---|---|---|
| `deploy/compose.yaml` | `ports: "8084:8084"` + 管理端口 `9305:9301` 映射宿主机 | **宿主机网络内可直接利用** |
| `deploy/k8s/notification/values.yaml` | `type: ClusterIP` | 仅集群内可达，取决于集群内网络策略 |

即：**compose 环境下该缺口可直接利用**。

### 修复内容

`WebSocketAuthFilter` 复用 `InternalCallCrypto` 校验签名，受同一开关
`cloud-infra.security.verify-internal-sign` 控制（与 HTTP 侧同名同语义），默认
`false` 兼容存量部署，生产应置 `true`：

- 密钥经 `InternalCallSecretProvider` 获取（可选注入，缺配置时**默认拒绝**而非放行）
- 时间戳非法、签名缺失、超出 5 分钟时间窗 一律拒于握手前
- 不新增任何配置概念，与 HTTP 侧共用同一密钥与开关

### 测试

- 单元测试 `WebSocketAuthFilterTest` 新增 7 项（5 → 12）：有效签名放行、无签名拒绝、
  伪造密钥拒绝、超窗拒绝、时间戳非法拒绝、缺密钥提供者 fail-closed、验签默认关闭兼容存量
- 集成测试 `WebSocketIdentityTrustIT` 已**翻转为断言修复后行为**（记录当前行为 → 验证期望行为）：
  伪造 `X-User-Id` 无签名被拒于握手前；网关注入的有效签名可正常建连；缺 `X-User-Id` 仍被拒

### 部署注意

开启此开关后，**直连 notification-service 的 WebSocket 客户端将全部被拒**
（无签名），必须经网关访问。存量直连调试场景需保持 `verify-internal-sign=false`。

## 剩余验收项（需搭建 nginx 服务，属"新建"而非"验收"）

浏览器升级、容器证书挂载、管理健康检查三项均需完整 compose 栈，而
`deploy/compose.yaml` **当前没有 nginx 服务**（`deploy/nginx/notification-wss.conf`
无对应容器），即该链路尚未搭建。直连 TLS 路径已存在并文档化
（`application-prod.yml` + `compose.notification-tls.yaml` + `deploy/ssl/notification/`），
nginx 是可选的第二条路径。是否搭建应先回答“这个 WebSocket 端点的用户侧消费者是谁”
（仓库内无前端代码），再单独评估。

## 生产入口验收面盘点（2026-12-11，决策 A 之后）

按 2026-12-10 决策 A（不建 nginx 第二路、网关直连 TLS 为唯一生产入口），上节「剩余验收项」
中依赖 nginx 的部分（浏览器经 nginx 升级、nginx 证书挂载）已无对象，**不再是待办**。
剩余真正的验收面收敛为网关直连 TLS 一条路径，四项均须在有真实消费者时执行：

1. **消费者确认**：仓库内无前端代码，先确认 WebSocket 端点的用户侧消费者是谁（浏览器页面、
   客户端或第三方对接方）；无消费者则本事项的其余验收无执行对象。
2. **证书与终止**：经网关直连 TLS（`application-prod.yml` + `compose.notification-tls.yaml`
   + `deploy/ssl/notification/` 已文档化路径）完成一次真实 `wss://` 建连，证书链可信、
   非自签或自签已在消费者侧受信（通过标准待消费者确认后定）。
3. **浏览器兼容**：目标浏览器矩阵下完成握手、心跳保活、断线重连三项（通过标准待定，见下）。
4. **健康与可观测**：TLS 端口健康检查通过，连接数/心跳指标在监控面可见。

**通过标准登记（待定，须产品侧确认后生效）**：浏览器矩阵范围、心跳超时阈值、重连策略上限、
证书来源（自签或受信机构）四项均未定；在定标之前只登记不执行，避免"验了但不知算不算过"。
定标的同时应指明验收执行环境（完整 compose 栈或独立环境），因为证书挂载与健康检查都依赖它。

**定标选项呈报（2026-12-11，待用户拍板，未生效）**：四项各给出可执行选项，选定后按选定项验收：

| 项 | 选项 | 说明 |
| :--- | :--- | :--- |
| 浏览器矩阵 | B1 两家主流最新版 | Chrome + Edge 最新版各一，成本最低 |
| | B2 三家含 Firefox | 增测成本，覆盖更广 |
| | B3 仅登记后续产品接入时再验 | 仓库无前端消费者时最诚实 |
| 心跳阈值（server 侧 idle 断开） | H1 收紧至 30 秒 | 断开判定快，但弱网易误杀 |
| | H2 60 秒 | 容忍弱网抖动 |
| | H3 沿用现值 30 分钟（已核实） | `WebSocketConfig.java:38` `setMaxSessionIdleTimeout(30 * 60 * 1000L)`，文本 ping/pong 为客户端发起、服务端无固定推送节奏 |
| 重连策略 | R1 指数退避上限 30 秒 | 客户端标准做法 |
| | R2 固定间隔 5 秒 | 实现简单、重试频繁 |
| | R3 不验重连（断开即终态） | 通知场景可接受则最简 |
| 证书来源 | C1 自签（消费者侧受信） | 内网/验收环境首选，零采购 |
| | C2 受信机构证书 | 公网生产所需 |

**执行前置核查（2026-12-11，后于上拉取请求，未生效）**：定标方向之外尚有一处结构事实须先定。
现有文档里的直连 TLS 指向通知服务自身 8084 端口，网关路由的 `/notification/**` 经 `lb://`
转发到服务发现实例，且网关本身未配 TLS 终止。也就是说“网关直连 TLS 为唯一生产入口”
与当前实物是两件事：网关直连需要网关侧 TLS 终止与 WebSocket 升级转发；服务直连则要回答
身份头从哪里来、公网能否伪造。定标拍板时应一并指明走哪条执行路径，避免选了组合却无入口可验。
在该路径定版前，本节其余验收继续登记、不执行。

**双路对照表（2026-12-11，待拍板，未生效）**：

| 路径 | 入口 | 身份来源 | 要补什么 | 浏览器原生 WS 能否直连 |
| :--- | :--- | :--- | :--- | :--- |
| G 网关入口 | 网关 9000 终止 TLS 后转发 `/notification/**` | 网关验签后注入身份头与内部签名 | 网关 TLS 终止、WebSocket 升级透传验证 | 否，浏览器不能自加头，仍需网关或代理注入 |
| S 服务直连 | 通知服务 8084 自行终止 TLS | 同上，服务侧验签默认开 | 仅剩容器实测与证书链确认 | 否，同样不能自加头 |

两路共同前提：浏览器原生 WebSocket 不能设置自定义头，真实浏览器消费者必须经网关或可信代理注入身份；
无此注入层时，浏览器矩阵验收没有可执行对象。拍板请在 G/S 二选一之外，一并指明浏览器消费者是否存在、
注入层由谁承担。

建议默认组合：**B3 + H3 + R1 + C1**（仓库无真实消费者时先以 C1 自签在验收环境完成一次
`wss://` 建连与心跳冒烟，浏览器矩阵待产品接入时按 B1/B2 补验）；若已有确定的外部消费者，
改选 B1 + C2 并指明消费者与证书链。拍板时请一并指明验收执行环境。

**代理建议待拍板（2026-12-11，未生效）**：路径选 **S 服务直连**（网关侧零 TLS 实物，
新建网关终止属无消费者倒逼的纯投入；服务直连 TLS 实物在场，只剩一次真实建连验收），
组合 **B3 + H3 + R1 + C1**。前提仍是暂无真实浏览器消费者；若消费者已确定，
结论反转，应选 B1 + C2 并走网关入口。用户确认「按建议实施」覆盖梯队一、二的
guard 与文档类改动，本节定标一项不在其内，继续等用户点名生效。

## 不在本 issue 范围

- WS 集群扩展 (Redis pub/sub, 留 M7+)
- WS 性能压测 (留 benchmark)
- 浏览器兼容性测试 (留 QA)

## 关联

- PRD M7-03
- 现有 WebSocketConfig / NotificationWebSocketHandler
- HeaderAuthenticationFilter (跨服务认证)
- M6-01 多租户 (tenant_id 透传到 WS)
