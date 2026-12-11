# 删除端点: 实现已就绪但未开放 —— 待产品契约决策

Status: closed (2026-12-10) — B 方案：开放硬删除端点
Priority: P2 (闭)
Owner: 待定 (需产品侧确认)
Module: file-service
Depends: 无 (技术调研已完成)

## 结论先行

`IFileService.delete` 的实现**完整可用**, 但**没有任何 HTTP 端点暴露它**,
且全仓**只有测试代码调用它**。这不是「功能没写完」, 而是「写完了但没决定要不要开」。

阻塞点是**产品契约**, 不是技术可行性 —— 所以 AI 不擅自实现。

## 事实依据（2026-10-06 全部实测, 非推断）

### 1. 服务层实现完整

`cloud-infra-modules/file-service/.../FileServiceImpl.java:227`

```java
public boolean delete(Long fileId, Long userId) {
    FileMetadata metadata = metadataMapper.selectById(fileId);
    if (metadata == null) return false;

    // 写权限校验（含上传者本人或授权用户）
    if (!permissionService.hasAccess(userId, fileId, "WRITE")) {
        throw new BusinessException(ErrorCode.NO_PERMISSION, "You do not have permission to delete this file");
    }

    StorageStrategy strategy = storageFactory.resolveForRead(metadata.getFilePath());
    boolean deleted = strategy.delete(metadata.getFilePath());

    if (deleted) {
        // 释放配额：优先使用元数据中的真实上传者，回退到当前操作者
        Long ownerId = parseUploader(metadata.getUploader());
        if (ownerId == null) ownerId = userId;
        if (metadata.getFileSize() != null) {
            quotaService.release(ownerId, metadata.getFileSize());
        }
        versionMapper.delete(...);   // 版本清理
        return metadataMapper.deleteById(fileId) > 0;
    }
    return false;
}
```

已覆盖: 存在性检查 → 细粒度 WRITE 权限 → **真实存储删除** → 配额释放 → 版本清理 → 元数据删除。

### 2. 控制器 9 个端点中无删除

`FileController.java` 实测 9 个 `@(Get|Post|Put|Delete)Mapping`: presign-upload /
presign-download / presign-multipart-init / upload / update / download /
download version / history / search —— **均无 delete**。

### 3. 权限点体系已就绪, 唯独缺 delete

权威定义在迁移脚本 `V8__add_file_permission_seed.sql`:

| id | name | perms | method | path |
| --- | --- | --- | --- | --- |
| 20 | 文件上传 | `file:file:upload` | POST | /file/upload |
| 21 | 文件更新 | `file:file:update` | PUT | /file/update/{fileId} |
| 22 | 文件下载 | `file:file:download` | GET | /file/download/{fileId} |
| 23 | 文件历史 | `file:file:history` | GET | /file/history/{fileId} |
| 24 | 文件搜索 | `file:file:search` | GET | /file/search |

控制器 `hasPermi('file:file:*')` 与 `sys_permission` 表现存**完全对齐**
(实测差集为空) —— 即现有约定清晰, 加一个 delete 端点是顺着既有约定走。

数据库实测: `sys_permission` 共 38 条, 其中 `file:%` 恰 5 条(id 20-24), 无 delete。

### 4. 生产代码零调用

全仓 `delete(...)` 的调用方只有测试代码。

## 需要决策的问题

**Q1: 要不要开放删除端点?**
若要, 需新增 `DELETE /file/{fileId}` + `file:file:remove` 权限点(id 25) + 迁移脚本。

**Q2: 硬删除还是回收站?**

| 方案 | 代价 | 适用 |
| --- | --- | --- |
| 硬删除（现状实现） | 不可逆, 误删无法恢复 | 文件管理类产品惯例 |
| 回收站 | 需加 `deleted_at` 列 + 恢复端点 + 定时清理 | 有合规/审计要求的场景 |

⚠️ 这是**不可逆的产品契约决策**, 且实现侧目前是硬删除 —— 若上回收站,
需要改的是**数据模型 + 已写好的实现**, 不是加个端点那么简单。

**Q3: 配额释放时机对不对?**
现状是「存储删除成功后才释放配额」。若存储删除失败, 配额不释放 ——
这个行为是对的（文件还在, 额度还占着）。需确认是否与产品预期一致。

## 若决定开放, 需要改什么（预估）

1. `FileController` 新增端点 + `@PreAuthorize("@ss.hasPermi('file:file:remove')")`
## 决策与落地结案（2026-12-10）

**决策 B 落地**：开放硬删除端点（服务层已有语义：存储删除成功才被吞为已删、先删版本再删主行）。
结案前实测现状与本文件上部「从未对外开放」的记载已不一致——端点与权限种子在后续代码基线清理中补齐：

```
端点    DELETE /file/{fileId} + file:file:remove（FileController，@PreAuthorize 已挂）
种子    V19__add_file_remove_permission_seed.sql（id=44，ON CONFLICT DO NOTHING）；
        任意授权可达：file 种子 V1-V3 既有 4 条 file 权限，V19 补 remove 一条
网关    /file/** → cloud-infra-file-service（file-service.yaml）
守卫    system-module ControllerAuthorizationTest（2026-09-30 起守护非 /internal/ 须 @PreAuthorize）
集成    FileHttpFlowIntegrationTest.deleteEndpointRemovesFileOverHttp：有权限户上传→删除→再下载取不到原内容
```

事项正文上部的「新迁移脚本插入 `(25, ...)`」为决策前草案，已被 V19 实际落地取代
（权限 id 44 非 25，路径 `/file/{fileId}` 与草案一致），不要据此再写迁移。

**留边角已补齐（2026-12-11，PR #168，合并提交 `769b10d1`）**：

- 无权限户的删除拒绝用例：`FileHttpFlowIntegrationTest.deleteWithoutPermissionGets403AndFileSurvives`
  （`@Order(4)`，经 HTTP 断业务码 403、元数据行与配额不变、拒绝后仍可下载原内容）。
- 存储删除失败不释放配额的集成断言：`FileHttpFlowIntegrationTest.deleteStorageFailureKeepsMetadataAndQuota`
  （`@Order(5)`，经 `FailingDeleteStorageStrategy` 注入失败，断失败信封、元数据/配额/物理对象三方保留、仍可下载）。
  两用例仅改测试文件、零生产代码改动；PR #168 的 CI 五项检查全绿（Benchmark/Docker 按无标签预期跳过）。
- 负向对照（2026-12-11，取证 PR #169 已关闭未合并，运行 `48726337678`）：变异「吞掉存储删除失败异常」
  使 file-service 三项既有删除单测变红（`keepsMetadataWhenStorageDeleteFails`、
  `storageDeleteFailureThrowsAndSkipsDb`、`delete_whenStorageDeleteFails_shouldThrowAndNotTouchDb`），
  证明存储失败不落库语义有守护。须如实注明边界：单测阶段 BUILD FAILURE 后集成测试未执行，
  两个新 HTTP 用例未取得「变异后变红」的直接证据；摘掉删除端点 `@PreAuthorize` 的变异亦未单独取证
  （服务层权限门仍在，预期该用例仍绿）。合并后主干 CI `48724434745` 与 E2E `48724434830` 均为 `RUN_OK`。
- 负向对照 A 轮（2026-12-11，取证 PR #171 已关闭未合并，运行 `48741579951`）：变异「删除双门全开」
  （摘控制器 `@PreAuthorize` + 服务层权限门与存储失败门全开）使 file-service 删除单测 8 失败 2 错误，
  覆盖权限门（`delete_withoutPermission_shouldThrowException`、`noStorageTouchedWithoutPermission`、
  `missingWritePermissionYields403`）与存储失败门两类语义；质量门同期因 SpotBugs 检出变异常量条件红，
  属变异系统性副作用、不作被检语义结论。边界更正：集成阶段与单测同属一个 CI 作业后续步骤，
  单测红即终止集成步骤，故两条新 HTTP 用例仍未取得「变异后变红」的直接证据；将来取证须用
  跳过单测只跑 failsafe 的定向命令，或在独立作业中执行。主干未受影响（取证分支已删除）。
- 负向对照续证（2026-12-11，取证 PR #173 已关闭未合并，运行 `48783529436`）：同双门变异重放，
  取证分支内给 CI 打包与集成两步加 `if: always()` 使集成阶段在单测红后仍执行；
  failsafe 日志中两条新 HTTP 用例直接变红——`deleteWithoutPermissionGets403AndFileSurvives`
  第 457 行断言 `$success=false`（实得 true）、`deleteStorageFailureKeepsMetadataAndQuota`
  第 508 行同断言失败（实得 true）。**HTTP 层证据缺口至此关闭**；上两行「未取得直接证据」为当时
  如实记录，保留作变迁痕迹，不再代表当前状态。主干 `ci.yml` 未改（`if: always()` 仅存在于已删除的取证分支）。
3. `ControllerAuthorizationTest` 守护（现有约定: 非 `/internal/` 端点必须有 `@PreAuthorize`）
4. 集成测试: 权限拒绝 / 配额释放 / 版本清理 / 存储删除失败时不释放配额

## 记录本 issue 的原因

这类「实现已就绪但未开放」的能力, 若只在对话里提一句就过去,
下一个人会重新调研一遍。把**已验证的事实**与**待决策的问题**分开写清楚,
使决策本身不需要重复取证。

## 取证过程中踩的两个坑（与本项目已有教训同型）

1. **查错了表, 得到一个假的「不存在」。** 第一次查 `select perms from sys_menu
   where perms like 'file:%'` 返回空, 我据此写了「权限点体系里没有 file 相关条目」。
   实际错误有两个: `sys_menu` 的主键列是 `id` 而非 `menu_id`（那次查询直接报错）;
   更重要的是**权限点根本不在 `sys_menu`**, 而在 `sys_permission` —— 正确查询立刻
   返回 5 条 `file:%` 记录。

   即「查不到」有两种解释, 必须区分: **对象查错了** vs **对象确实为空**。
   若不复核列名就会把探针失败读成业务结论（第五课）。

2. **我自己写的 echo 也是错的。** 查出 5 条记录后, 我在同一段脚本里写了
   `echo "  ↑ 空 = 权限点确实不存在"` —— 这行是**基于上一次错误结论**预设的,
   若不逐行核对输出, 它会与实际结果矛盾并被后续推理当真。

   教训: **判据旁不能放基于旧结论写的解释性文案**, 否则探针纠正了,
   文案还在说反话。正确做法是让文案随数据生成, 或干脆不写。
