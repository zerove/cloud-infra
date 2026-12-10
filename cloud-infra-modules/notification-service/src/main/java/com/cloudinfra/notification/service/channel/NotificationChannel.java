package com.cloudinfra.notification.service.channel;

import com.cloudinfra.notification.domain.Notification;

import java.util.List;

/**
 * 通知渠道接口 - 定义不同发送渠道的统一原语
 */
public interface NotificationChannel {
    /**
     * 获取渠道编码 (例如: "email", "sms", "websocket")
     */
    String getChannelCode();

    /**
     * 获取渠道优先级 (数值越小优先级越高)
     */
    default int getPriority() {
        return 100;
    }

    /**
     * 是否支持 HTML/富文本
     */
    default boolean supportsHtml() {
        return false;
    }

    /** 单个 session / target 的投递结果。 */
    record SessionSendResult(String sessionId, boolean delivered, String errorMessage) {
    }

    /** 渠道级返回值；session-based channel 可提供每个 session 的真实结果。 */
    record SendResult(List<SessionSendResult> sessionResults, boolean sessionBased) {
        public SendResult {
            sessionResults = sessionResults == null ? List.of() : List.copyOf(sessionResults);
        }

        public static SendResult notSessionBased() {
            return new SendResult(List.of(), false);
        }

        public static SendResult fromSessionResults(List<SessionSendResult> sessionResults) {
            return new SendResult(sessionResults, true);
        }

        public int attemptedSessions() {
            return sessionResults.size();
        }

        public int deliveredSessions() {
            return (int) sessionResults.stream()
                .filter(SessionSendResult::delivered)
                .count();
        }

        public int failedSessions() {
            return attemptedSessions() - deliveredSessions();
        }
    }

    /**
     * 发送通知内容
     *
     * <p>投递失败时抛 {@link RuntimeException}。不使用 {@code throws Exception}:
     * 现有实现均以未受检异常表达失败, 声明受检异常只会迫使调用方写无信息量的
     * {@code catch (Exception)}, 并掩盖真正的失败类型。</p>
     *
     * <p>渠道未接入真实 provider 或明确不支持时，抛
     * {@link ChannelUnsupportedException}; 不得仅写日志后正常返回。</p>
     *
     * @param userId 接收者ID
     * @param title 通知标题
     * @param content 通知内容
     */
    void send(Long userId, String title, String content);

    /**
     * 发送完整 notification，并在可获得时返回 per-session / per-target 结果。
     * 默认 adapter 复用 {@link #send}; session-based adapter 可覆写。
     */
    default SendResult sendWithResult(Notification notification) {
        send(
            notification.getUserId(),
            notification.getTitle(),
            notification.getContent()
        );
        return SendResult.notSessionBased();
    }
}
