package com.cloudinfra.notification.controller;

import com.cloudinfra.common.core.annotation.Idempotent;
import com.cloudinfra.api.notification.NotificationApi;
import com.cloudinfra.api.notification.dto.NotificationDTO;
import com.cloudinfra.api.notification.dto.NotificationHistoryResponse;
import com.cloudinfra.api.notification.dto.NotificationLogDTO;
import com.cloudinfra.api.notification.dto.NotificationRequest;
import com.cloudinfra.api.notification.dto.NotificationResponse;
import com.cloudinfra.api.notification.enums.NotificationStatus;
import com.cloudinfra.api.notification.enums.NotificationType;
import com.cloudinfra.common.core.domain.PageQuery;
import com.cloudinfra.common.core.domain.Result;
import com.cloudinfra.common.util.SecurityUtils;
import com.cloudinfra.notification.domain.Notification;
import com.cloudinfra.notification.domain.NotificationLog;
import com.cloudinfra.notification.domain.dto.NotificationSendRequest;
import com.cloudinfra.notification.service.INotificationService;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.util.List;
import java.util.stream.Collectors;

@Tag(name = "通知管理")
@RestController
@RequestMapping("/notification")
public class NotificationController implements NotificationApi {

    private final INotificationService notificationService;
    private final com.cloudinfra.notification.service.NotificationQuotaService quotaService;
    private final com.cloudinfra.notification.service.UserNotificationPreferenceService preferenceService;

    public NotificationController(INotificationService notificationService,
                                  com.cloudinfra.notification.service.NotificationQuotaService quotaService,
                                  com.cloudinfra.notification.service.UserNotificationPreferenceService preferenceService) {
        this.notificationService = notificationService;
        this.quotaService = quotaService;
        this.preferenceService = preferenceService;
    }

    /** 查询当前用户通知偏好。 */
    @Operation(summary = "查询当前用户通知偏好")
    @PreAuthorize("@ss.hasPermi('notification:history')")
    @GetMapping("/preferences")
    public Result<java.util.List<?>> getPreferences() {
        Long userId = com.cloudinfra.common.util.SecurityUtils.getUserId();
        return Result.success(preferenceService.listByUserId(userId));
    }

    /** 保存当前用户通知偏好。 */
    @Operation(summary = "保存当前用户通知偏好")
    @PreAuthorize("@ss.hasPermi('notification:history')")
    @PutMapping("/preferences")
    public Result<java.util.List<?>> savePreferences(
            @RequestBody java.util.List<com.cloudinfra.notification.domain.dto.NotificationPreferenceRequest> requests) {
        Long userId = com.cloudinfra.common.util.SecurityUtils.getUserId();
        return Result.success(preferenceService.saveForUser(userId, requests));
    }

    /** 查询当前用户通知配额。 */
    @Operation(summary = "查询当前用户通知配额")
    @PreAuthorize("@ss.hasPermi('notification:history')")
    @GetMapping("/quota")
    public Result<com.cloudinfra.notification.service.NotificationQuotaService.QuotaStatus> getQuota() {
        Long userId = com.cloudinfra.common.util.SecurityUtils.getUserId();
        return Result.success(quotaService.getQuotaStatus(userId));
    }

    @Override
    @Operation(summary = "发送通知")
    @PreAuthorize("@ss.hasPermi('notification:send')")
    @PostMapping("/send")
    // M6-02 Phase1: @Idempotent(REJECT) 防抖(非 REPLAY; 无假成功; 短窗口内重复 send 拒绝; 见 IdempotentAspect).
    @Idempotent(mode = Idempotent.Mode.REJECT, expireSeconds = 10)
    public Result<NotificationResponse> send(@Valid @RequestBody NotificationRequest request) {
        NotificationSendRequest sendRequest = new NotificationSendRequest(
                request.userId(),
                request.title(),
                request.content(),
                request.type(),
                request.channels(),        // 目标渠道
                request.templateCode(),    // 模版编码
                request.params(),          // 模版参数
                request.scheduleTime()     // 定时发送时间
        );
        notificationService.sendNotification(sendRequest);
        return Result.success(new NotificationResponse(null, "SENT"));
    }

    /**
     * 查询通知历史。
     *
     * @deprecated S2-B3 已实施：仅允许本人（{@code userId == currentUser}），跨用户 403；
     *     自助查询请使用 {@link #getMyHistory}。保留旧形状以兼容存量调用方。
     */
    @Override
    @Deprecated
    @Operation(summary = "查询通知历史（deprecated：仅本人；请使用 /notification/my/history）")
    @PreAuthorize("@ss.hasPermi('notification:history')")
    @GetMapping("/history")
    public Result<List<NotificationHistoryResponse>> getHistory(
            @RequestParam Long userId,
            @RequestParam(required = false) NotificationStatus status,
            @RequestParam(required = false) NotificationType type,
            @RequestParam(defaultValue = "1") Integer page,
            @RequestParam(defaultValue = "10") Integer size) {
        // S2-B3: 旧接口禁止跨用户查询；自助查询请使用 /notification/my/history
        Long current = SecurityUtils.getUserId();
        if (current == null || !current.equals(userId)) {
            return Result.fail(403, "禁止查询他人通知历史，请使用 /notification/my/history");
        }

        // 校验分页参数（size 上限 100，防止大分页拖垮 DB）
        int safePage = Math.max(page, 1);
        int safeSize = Math.min(Math.max(size, 1), 100);
        List<Notification> notifications = notificationService.getNotificationHistory(userId, safePage, safeSize);
        List<NotificationHistoryResponse> responses = notifications.stream()
                .map(n -> new NotificationHistoryResponse(
                    n.getId(), n.getType(), n.getTitle(), n.getContent(), n.getStatus(), n.getCreateTime()))
                .collect(Collectors.toList());
        return Result.success(responses);
    }

    @Override
    @Operation(summary = "将通知标记为已读")
    @PreAuthorize("@ss.hasPermi('notification:read')")
    @PutMapping("/read/{id}")
    public Result<Void> markAsRead(@PathVariable("id") Long id) {
        Long userId = com.cloudinfra.common.util.SecurityUtils.getUserId();
        try {
            notificationService.markAsRead(id, userId);
            return Result.success();
        } catch (com.cloudinfra.common.core.exception.BusinessException e) {
            Integer code = e.getCode();
            if (code != null && code.equals(com.cloudinfra.common.core.exception.ErrorCode.NO_PERMISSION.getCode())) {
                return Result.fail(403, e.getMessage());
            }
            if (code != null && code.equals(com.cloudinfra.common.core.exception.ErrorCode.RESOURCE_NOT_FOUND.getCode())) {
                return Result.fail(404, e.getMessage());
            }
            // 未预期错误码: 原样上抛给全局处理器, 不吞掉
            throw e;
        }
    }

    @Override
    @Operation(summary = "根据关键词搜索通知")
    @PreAuthorize("@ss.hasPermi('notification:search')")
    @GetMapping("/search")
    public Result<List<NotificationDTO>> searchNotifications(@RequestParam String keyword) {
        List<Notification> notifications = notificationService.searchNotifications(keyword, new PageQuery()).getRecords();
        return Result.success(notifications.stream()
                .map(this::mapToDTO)
                .collect(Collectors.toList()));
    }

    /**
     * 获取特定用户的发送审计日志。
     *
     * @deprecated S2-B3 已实施：仅允许本人（{@code userId == currentUser}），跨用户 403；
     *     自助查询请使用 {@link #getMyLogs}。可信审计聚合请走内部 HMAC 契约。
     */
    @Override
    @Deprecated
    @Operation(summary = "获取用户发送审计日志（deprecated：仅本人；请使用 /notification/my/logs）")
    @PreAuthorize("@ss.hasPermi('notification:logs')")
    @GetMapping("/logs")
    public Result<List<NotificationLogDTO>> getLogs(@RequestParam Long userId) {
        // S2-B3: 旧接口禁止跨用户查询；自助查询请使用 /notification/my/logs
        Long current = SecurityUtils.getUserId();
        if (current == null || !current.equals(userId)) {
            return Result.fail(403, "禁止查询他人发送审计日志，请使用 /notification/my/logs");
        }
        List<NotificationLog> logs = notificationService.getLogs(userId);
        return Result.success(logs.stream()
                .map(this::mapToLogDTO)
                .collect(Collectors.toList()));
    }

    @Override
    @Operation(summary = "查询当前用户通知历史")
    @PreAuthorize("@ss.hasPermi('notification:history')")
    @GetMapping("/my/history")
    public Result<List<NotificationHistoryResponse>> getMyHistory(
            @RequestParam(required = false) NotificationStatus status,
            @RequestParam(required = false) NotificationType type,
            @RequestParam(defaultValue = "1") Integer page,
            @RequestParam(defaultValue = "10") Integer size) {
        Long userId = SecurityUtils.getUserId();
        return getHistory(userId, status, type, page, size);
    }

    @Override
    @Operation(summary = "查询当前用户发送审计日志")
    @PreAuthorize("@ss.hasPermi('notification:logs')")
    @GetMapping("/my/logs")
    public Result<List<NotificationLogDTO>> getMyLogs() {
        Long userId = SecurityUtils.getUserId();
        return getLogs(userId);
    }

    @Override
    @PreAuthorize("denyAll()")
    public Result<List<NotificationLogDTO>> getInternalLogs(Long userId) {
        // 实际处理由 InternalNotificationController（/internal/**，HMAC 保护）承担。
        // 此处仅满足 NotificationApi 契约；denyAll 防止接口注解继承导致的意外暴露。
        return Result.fail(403, "请通过内部契约访问");
    }

    private NotificationDTO mapToDTO(Notification n) {
        return new NotificationDTO(
                n.getId(),
                n.getUserId(),
                n.getType(),
                n.getTitle(),
                n.getContent(),
                n.getStatus(),
                n.getCreateTime(),
                n.getReadTime()
        );
    }

    private NotificationLogDTO mapToLogDTO(NotificationLog l) {
        var dto = new NotificationLogDTO();
        dto.setNotificationId(l.getNotificationId());
        dto.setChannelCode(l.getChannelCode());
        dto.setStatus(l.getStatus());
        dto.setErrorMessage(l.getErrorMessage());
        dto.setCreateTime(l.getCreateTime());
        return dto;
    }
}
