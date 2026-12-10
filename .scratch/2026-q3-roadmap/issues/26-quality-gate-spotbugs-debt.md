# 质量门存量清理: SpotBugs 剩余业务模块

Status: closed（2026-12-10 五模块实测全零）
Priority: P2
Owner: AI Agent
Module: cloud-infra-auth / file-service / notification-service / search-service / system-module
Depends: 无

## 背景 (2026-09-29)

排查 M7-02 时发现 `master` 上 CI 质量门本就失败。本轮已清零:

- **Checkstyle**: 全 21 模块 0 违规 (原先 35+ 处)
- **SpotBugs**: common / api / codegen-core / codegen-maven-plugin /
  framework-{security,tracing,redis,grpc,web,mybatis} / gateway / starter 全部 0

剩余存量集中在五个业务模块, 均为机械性问题, 单独成 issue 以便独立评审。

## 现状盘点

`mvn -o compile spotbugs:check` 当前报告:

### cloud-infra-auth (7)

| 文件 | 模式 | 性质 |
|---|---|---|
| `config/SecurityConfig.java` | `THROWS_METHOD_THROWS_CLAUSE_BASIC_EXCEPTION` | 误报 (同 starter, Spring Security 固有签名) |
| `domain/LoginUser.java` | `SE_NO_SERIALVERSIONID` | 可加 `serialVersionUID` 或移除 `Serializable` |
| `domain/SecurityUser.java` | `EQ_DOESNT_OVERRIDE_EQUALS` | ✅ **已核实为误报** (2026-09-29): 父类 `org.springframework.security.core.userdetails.User` 已实现 `equals`/`hashCode` (按 `username`), `SecurityUser` 直接继承。SpotBugs 该规则不计入继承实现。另经全仓检索, `SecurityUser` 未被用作任何 Map/Set 键或缓存键, 无实际风险 |
| `domain/SecurityUser.java` | `SE_NO_SERIALVERSIONID` | 同 LoginUser |
| `service/SysLoginService.java:74` | `NP_NULL_ON_SOME_PATH_FROM_RETURN_VALUE` | 误报 (下一行即 `fullUser == null` 判空) |
| `service/SysLoginService.java:48` | `URF_UNREAD_FIELD` passwordEncoder | **真实冗余**: 密码校验已委托 `authenticationManager`, 该字段只写不读 |

### file-service (6+)

`FileSecurityConfig` throws 子句 (误报)、`FilePermissionService.levelRank`
大小写未加 Locale、`FileServiceImpl` 两处裸 `RuntimeException`、
`MinioStorageStrategy.delete/exists` 过宽 `catch (Exception)`。

### notification-service / search-service / system-module

待 `mvn -o compile spotbugs:check` 逐模块推进时确认。

## 验收标准

1. `mvn -o compile spotbugs:check` 全绿
2. `mvn -o checkstyle:check` 保持全绿
3. `mvn -o test` 保持 0 失败
4. 每条豁免都必须在 `spotbugs-exclude.xml` 内附理由注释, 不允许裸排除
5. `SecurityUser` 的 `equals`/`hashCode` 需给出明确结论 (补实现或说明不需要),
   不允许静默忽略

## 不在本 issue 范围

- 性能压测、运行时验收
- M7-04 CDC / M7-05 模板市场 / M7-06 编辑器插件

## 关闭记录（2026-12-10 实测，JDK 25，离线）

开工先全仓复测推翻 2026-09-29 盘点：五模块 SpotBugs 全部为 0，无任何代码修改即满足验收 1/2/4；逐项核对登记结论：

- `auth`：`LoginUser`/`SecurityUser` 均已有 `serialVersionUID`；`SecurityUser` 相等性维持 09-29 核实结论（父类 `User` 已按用户名实现 `equals`/`hashCode`，且未被用作键）——明确结论：**不需要补实现**，非静默忽略；`SysLoginService` 的冗余 `passwordEncoder` 字段已不存在（密码校验委托 `AuthenticationManager`）
- `file-service`：登记三项均已消除——`levelRank` 已加 `Locale.ROOT`、`FileServiceImpl` 无裸 `RuntimeException`、`MinioStorageStrategy` 无过宽 catch 命中
- `notification` / `search`：实测为 0（09-29 未盘点项）
- `system-module`：实测为 0。注：其测试编译曾因本地仓底座 jar 停留在 11-27（早于 12-01 源码新增 `STARTUP_TIMEOUT`）报错，重装底座后单测 131 项全绿，属本地环境问题非代码缺陷
- 验收 3（单测 0 失败）：auth 27、file、notification、search、system 131 逐模块复跑全绿（search 1 项跳过为既有）
- 持续集成接线：`.github/workflows/ci.yml:119` 质量门禁作业本来就执行 `mvn checkstyle:check spotbugs:check pmd:check` 全模块，本次清零由该门禁持续守护，无需新工作

## 关联

- 本轮提交: `e51ea3d` / `8ba2571` / `c1e1437`
- `spotbugs-exclude.xml` / `checkstyle.xml`
