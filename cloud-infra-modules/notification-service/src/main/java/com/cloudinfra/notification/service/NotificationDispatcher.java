package com.cloudinfra.notification.service;

import com.baomidou.mybatisplus.core.conditions.query.LambdaQueryWrapper;
import com.cloudinfra.api.notification.enums.NotificationStatus;
import com.cloudinfra.notification.domain.Notification;
import com.cloudinfra.notification.domain.NotificationLog;
import com.cloudinfra.notification.domain.dto.NotificationSendRequest;
import com.cloudinfra.notification.mapper.NotificationDispatchMapper;
import com.cloudinfra.notification.mapper.NotificationLogMapper;
import com.cloudinfra.notification.service.channel.ChannelUnsupportedException;
import com.cloudinfra.notification.service.channel.NotificationChannel;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Component;

import java.util.Arrays;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.stream.Collectors;

/**
 * 通知渠道分发器 (issue 27 决策 2)
 *
 * <p>把原先内嵌在 {@code NotificationServiceImpl} 的分发逻辑独立出来, 供两个入口复用:
 * <ul>
 *   <li>{@code NotificationDispatchConsumer} — MQ 消费端 (快路径)</li>
 *   <li>{@code NotificationDispatchRecoveryTask} — 定时补扫 (崩溃恢复路径)</li>
 * </ul>
 *
 * <p><b>分发失败不抛异常</b>: 可重试渠道失败已把行退回 {@code PENDING},
 * 由 {@code NotificationDispatchRecoveryTask} 按时间间隔重投 (达到上限置
 * {@code FAILED}); 仅剩 {@code UNSUPPORTED} 渠道时进入终态 {@code FAILED}。
 * 结果如实落到 {@code dispatch_status} 与 {@code sys_notification_log},
 * 包含 {@code SUCCESS} / {@code FAIL} / {@code UNSUPPORTED} /
 * {@code PARTIAL} / {@code SKIPPED}, 便于观测与人工介入。
 */
@Slf4j
@Component
@RequiredArgsConstructor
public class NotificationDispatcher {

    /** 补扫重试上限。超过后置 FAILED, 不再自动重投, 转人工介入。 */
    public static final int MAX_ATTEMPTS = 3;

    private final NotificationDispatchMapper dispatchMapper;
    private final NotificationLogMapper logMapper;
    private final NotificationRouter notificationRouter;
    private final ExecutorService dispatchExecutor;

    /**
     * 分发一条通知到所有目标渠道, 并落库分发结果。
     *
     * <p>调用方需已通过 {@code claimDispatch} 完成 CAS 抢占, 本方法不重复抢占。</p>
     */
    public void dispatch(Long notificationId) {
        Notification notification = dispatchMapper.findById(notificationId);
        if (notification == null) {
            log.warn("[Dispatch] 通知不存在, 跳过: id={}", notificationId);
            return;
        }

        List<NotificationChannel> availableChannels = resolveChannels(notification);
        if (availableChannels.isEmpty()) {
            log.info("[Dispatch] 无可用渠道, 直接标记已分发: id={}", notificationId);
            dispatchMapper.markDispatched(notificationId);
            return;
        }

        Map<String, ChannelSendOutcome> perChannelOutcomes = findPriorOutcomes(notificationId);
        List<NotificationChannel> channelsToAttempt = availableChannels.stream()
            .filter(channel -> shouldAttempt(perChannelOutcomes.get(channel.getChannelCode())))
            .toList();

        if (channelsToAttempt.isEmpty()) {
            log.info("[Dispatch] 没有需要重试的失败渠道: id={}", notificationId);
            persistOutcome(notification, perChannelOutcomes);
            return;
        }

        log.info("[Dispatch] 开始分发: id={}, channels={}", notificationId,
            channelsToAttempt.stream().map(NotificationChannel::getChannelCode).collect(Collectors.toList()));

        List<CompletableFuture<ChannelSendResult>> futures = channelsToAttempt.stream()
            .map(channel -> CompletableFuture.supplyAsync(
                () -> sendToChannel(notification, channel), dispatchExecutor))
            .toList();

        CompletableFuture.allOf(futures.toArray(new CompletableFuture[0]))
            .join();

        List<ChannelSendResult> currentResults = futures.stream()
            .map(CompletableFuture::join)
            .toList();

        for (ChannelSendResult result : currentResults) {
            perChannelOutcomes.put(result.channelCode(), result.outcome());
        }

        persistOutcome(notification, perChannelOutcomes);
    }

    /**
     * 依据通知记录还原目标渠道。
     *
     * <p>渠道路由需要原始的 {@code NotificationSendRequest}; 分发在 MQ 消费端异步执行,
     * 补扫重投时更早已不可得, 故用通知记录中的字段重建一个等价请求。</p>
     *
     * <p><b>渠道必须取自 {@code channels} 列 (2026-09-30 修复)</b>: 原实现恒传 {@code null},
     * 而 {@code NotificationRouter} 在渠道为空时会回落到"所有可用渠道" ——
     * 于是调用方明确要求 {@code channels=["email"]} 时, 用户会额外收到短信与
     * WebSocket 推送 (实测一次通知落 3 条 SUCCESS 日志), 属过度发送。</p>
     *
     * <p>{@code channels} 为空表示该通知写于本列加入之前 (历史数据), 此时保持原有的
     * 按偏好路由行为, 不做改变。</p>
     */
    private List<NotificationChannel> resolveChannels(Notification notification) {
        List<String> requested = decodeChannels(notification.getChannels());
        NotificationSendRequest request = new NotificationSendRequest(
            notification.getUserId(),
            notification.getTitle(),
            notification.getContent(),
            notification.getType(),
            requested,  // 还原调用方请求的渠道; 为空则交由偏好路由决定
            null,   // 模板已在入库前渲染完成
            Map.of(),
            null    // 不再调度
        );
        return notificationRouter.route(request);
    }

    private List<String> decodeChannels(String stored) {
        if (stored == null || stored.isBlank()) {
            // 未指定渠道时返回空集合而非 null: NotificationRouter 的判定是
            // `channels() != null && !channels().isEmpty()`, 两者走同一条 else 分支
            // (交由偏好路由决定), 因此改成空集合不改变行为, 且省掉每层调用方的 null 防御。
            return List.of();
        }
        return Arrays.stream(stored.split(","))
            .map(String::trim)
            .filter(s -> !s.isEmpty())
            .toList();
    }

    private ChannelSendResult sendToChannel(Notification notification, NotificationChannel channel) {
        String code = channel.getChannelCode();
        long startTime = System.currentTimeMillis();
        try {
            NotificationChannel.SendResult sendResult = channel.sendWithResult(notification);
            ChannelSendOutcome outcome = toChannelOutcome(sendResult);
            saveLog(notification.getId(), code, logStatus(outcome), sessionDiagnostic(sendResult, outcome),
                System.currentTimeMillis() - startTime);
            log.info("[Dispatch] 渠道 {} send 正常返回，outcome={} -> 通知 {} 用户 {}", code, outcome,
                notification.getId(), notification.getUserId());
            if (sendResult.sessionBased()) {
                log.info("[Dispatch] per-session outcomes: channel={}, attempted={}, delivered={}, failed={}, results={}",
                    code, sendResult.attemptedSessions(), sendResult.deliveredSessions(),
                    sendResult.failedSessions(), sendResult.sessionResults());
            }
            return new ChannelSendResult(code, outcome);
        } catch (ChannelUnsupportedException channelUnsupported) {
            // 不重抛: 渠道未接入真实 provider 不应被记为 SUCCESS；仅含 UNSUPPORTED 时终态，不单独触发重试。
            saveLog(notification.getId(), code, "UNSUPPORTED", channelUnsupported.getMessage(),
                System.currentTimeMillis() - startTime);
            log.warn("[Dispatch] 渠道 {} 未配置真实投递实现 -> 通知 {}: {}", code, notification.getId(),
                channelUnsupported.getMessage());
            return new ChannelSendResult(code, ChannelSendOutcome.UNSUPPORTED);
        } catch (RuntimeException channelFailure) {
            // 不重抛: MQ 侧已有重试与 DLQ, 此处只如实记录
            saveLog(notification.getId(), code, "FAIL", channelFailure.getMessage(),
                System.currentTimeMillis() - startTime);
            log.error("[Dispatch] 渠道 {} 失败 -> 通知 {}: {}", code, notification.getId(),
                channelFailure.getMessage());
            return new ChannelSendResult(code, ChannelSendOutcome.FAILED);
        }
    }

    private ChannelSendOutcome toChannelOutcome(NotificationChannel.SendResult sendResult) {
        if (!sendResult.sessionBased()) {
            return ChannelSendOutcome.SUCCESS;
        }
        int attempted = sendResult.attemptedSessions();
        int delivered = sendResult.deliveredSessions();
        if (attempted == 0) {
            return ChannelSendOutcome.SKIPPED;
        }
        if (delivered == attempted) {
            return ChannelSendOutcome.SUCCESS;
        }
        if (delivered == 0) {
            return ChannelSendOutcome.FAILED;
        }
        return ChannelSendOutcome.PARTIAL;
    }

    private String sessionDiagnostic(NotificationChannel.SendResult sendResult, ChannelSendOutcome outcome) {
        if (!sendResult.sessionBased() || outcome == ChannelSendOutcome.SUCCESS) {
            return null;
        }
        return "attempted=" + sendResult.attemptedSessions()
            + ", delivered=" + sendResult.deliveredSessions()
            + ", failed=" + sendResult.failedSessions()
            + ", results=" + sendResult.sessionResults();
    }

    private String logStatus(ChannelSendOutcome outcome) {
        return switch (outcome) {
            case SUCCESS -> "SUCCESS";
            case FAILED -> "FAIL";
            case UNSUPPORTED -> "UNSUPPORTED";
            case PARTIAL -> "PARTIAL";
            case SKIPPED -> "SKIPPED";
        };
    }

    /** 从 append-only per-channel logs 恢复每个 channel 的最新结果。 */
    private Map<String, ChannelSendOutcome> findPriorOutcomes(Long notificationId) {
        List<NotificationLog> logs = logMapper.selectList(
            new LambdaQueryWrapper<NotificationLog>()
                .eq(NotificationLog::getNotificationId, notificationId)
        );
        if (logs == null || logs.isEmpty()) {
            return new HashMap<>();
        }

        List<NotificationLog> ordered = logs.stream()
            .filter(logEntry -> logEntry.getChannelCode() != null && !logEntry.getChannelCode().isBlank())
            .sorted(Comparator.comparing(
                NotificationLog::getId,
                Comparator.nullsFirst(Long::compareTo)))
            .toList();

        Map<String, ChannelSendOutcome> priorOutcomes = new HashMap<>();
        for (NotificationLog logEntry : ordered) {
            ChannelSendOutcome outcome = mapLogOutcome(logEntry.getStatus());
            if (outcome != null) {
                priorOutcomes.put(logEntry.getChannelCode().trim(), outcome);
            }
        }
        return priorOutcomes;
    }

    private ChannelSendOutcome mapLogOutcome(String status) {
        if ("SUCCESS".equals(status)) {
            return ChannelSendOutcome.SUCCESS;
        }
        if ("UNSUPPORTED".equals(status)) {
            return ChannelSendOutcome.UNSUPPORTED;
        }
        if ("FAIL".equals(status)) {
            return ChannelSendOutcome.FAILED;
        }
        if ("PARTIAL".equals(status)) {
            return ChannelSendOutcome.PARTIAL;
        }
        if ("SKIPPED".equals(status)) {
            return ChannelSendOutcome.SKIPPED;
        }
        return null;
    }

    private boolean shouldAttempt(ChannelSendOutcome priorOutcome) {
        return priorOutcome == null || priorOutcome == ChannelSendOutcome.FAILED;
    }

    /**
     * 落库分发结果。
     *
     * <p>已有 {@code SUCCESS} / {@code UNSUPPORTED} channel 不重复处理。
     * 只要仍有可重试 {@code FAILED} channel 就保持可重投；
     * 其余已处理 channel 保留历史 per-channel logs。仅含 {@code UNSUPPORTED} 时进入终态失败。</p>
     */
    private void persistOutcome(Notification notification, Map<String, ChannelSendOutcome> outcomes) {
        Long id = notification.getId();
        boolean anySuccess = outcomes.containsValue(ChannelSendOutcome.SUCCESS)
            || outcomes.containsValue(ChannelSendOutcome.PARTIAL);
        boolean retryableFailure = outcomes.containsValue(ChannelSendOutcome.FAILED);
        if (retryableFailure) {
            // 只重投 FAILED；SUCCESS / UNSUPPORTED channel 在重试时会被过滤掉。
            dispatchMapper.releaseDispatchClaim(id);
            log.warn("[Dispatch] 渠道失败, 退回待分发等待重试失败渠道: id={}", id);
        } else if (anySuccess) {
            // 所有可重试渠道已完成；不向已成功渠道重复发送。
            dispatchMapper.markDispatched(id);
            updateReadStatus(notification, NotificationStatus.SENT);
            log.info("[Dispatch] 分发完成: id={}", id);
        } else if (!outcomes.isEmpty()) {
            // 只剩 UNSUPPORTED / SKIPPED / terminal outcomes: 没有可重试 FAILED，终态失败交人工介入。
            dispatchMapper.markDispatchFailed(id);
            log.error("[Dispatch] 所有已选渠道均未完成投递，且无可重试失败渠道: id={}", id);
        } else {
            dispatchMapper.markDispatched(id);
            log.info("[Dispatch] 无需投递，分发完成: id={}", id);
        }
    }

    private void updateReadStatus(Notification notification, NotificationStatus newStatus) {
        if (notification.getStatus() == newStatus) {
            return;
        }
        Notification update = new Notification();
        update.setId(notification.getId());
        update.setStatus(newStatus);
        dispatchMapper.updateById(update);
    }

    private void saveLog(Long notificationId, String channelCode, String status,
                         String error, long duration) {
        NotificationLog entry = new NotificationLog();
        entry.setNotificationId(notificationId);
        entry.setChannelCode(channelCode);
        entry.setStatus(status);
        entry.setErrorMessage(error);
        entry.setDuration(duration);
        logMapper.insert(entry);
    }

    /**
     * 判定一条通知是否已达到重试上限。
     */
    public boolean exhausted(Notification notification) {
        Integer attempts = notification.getDispatchAttempts();
        return attempts != null && attempts >= MAX_ATTEMPTS;
    }

    /** 单个 channel 的结果与 channel code。 */
    private record ChannelSendResult(String channelCode, ChannelSendOutcome outcome) {
    }

    /** 单个 channel 的结果；UNSUPPORTED 与真实投递失败分开处理。 */
    private enum ChannelSendOutcome {
        SUCCESS,
        FAILED,
        UNSUPPORTED,
        PARTIAL,
        SKIPPED
    }
}
