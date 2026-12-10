package com.cloudinfra.notification.service.channel.impl;

import com.cloudinfra.api.notification.enums.NotificationStatus;
import com.cloudinfra.api.notification.enums.NotificationType;
import com.cloudinfra.notification.domain.Notification;
import com.cloudinfra.notification.service.channel.NotificationChannel.SendResult;
import com.cloudinfra.notification.service.channel.NotificationChannel.SessionSendResult;
import com.cloudinfra.notification.ws.NotificationWebSocketHandler;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;
import org.mockito.MockedStatic;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyLong;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mockStatic;

class WebSocketChannelTest {

    @Test
    void sendWithResultSendsFullNotificationPayloadAndReturnsPerSessionResults() {
        WebSocketChannel channel = new WebSocketChannel();
        Notification notification = notification();
        SessionSendResult sessionResult = new SessionSendResult("session-1", true, null);

        try (MockedStatic<NotificationWebSocketHandler> handler = mockStatic(NotificationWebSocketHandler.class)) {
            handler.when(() -> NotificationWebSocketHandler.pushToUserDetailed(anyLong(), any()))
                .thenReturn(List.of(sessionResult));

            SendResult result = channel.sendWithResult(notification);

            ArgumentCaptor<Object> payloadCaptor = ArgumentCaptor.forClass(Object.class);
            handler.verify(() -> NotificationWebSocketHandler.pushToUserDetailed(eq(1L), payloadCaptor.capture()));
            assertThat(result.sessionBased()).isTrue();
            assertThat(result.attemptedSessions()).isEqualTo(1);
            assertThat(result.deliveredSessions()).isEqualTo(1);
            assertThat(result.failedSessions()).isZero();
            assertThat(result.sessionResults()).containsExactly(sessionResult);

            @SuppressWarnings("unchecked")
            Map<String, Object> payload = (Map<String, Object>) payloadCaptor.getValue();
            assertThat(payload)
                .containsEntry("id", 99L)
                .containsEntry("type", NotificationType.ALERT.name())
                .containsEntry("title", "title")
                .containsEntry("content", "content")
                .containsEntry("status", NotificationStatus.UNREAD.name())
                .containsEntry("createTime", "2026-12-10T10:15:30");
        }
    }

    @Test
    void sendResultCountsPartialAndFailedSessions() {
        SendResult result = SendResult.fromSessionResults(List.of(
            new SessionSendResult("a", true, null),
            new SessionSendResult("b", false, "boom"),
            new SessionSendResult("c", false, "closed")
        ));

        assertThat(result.attemptedSessions()).isEqualTo(3);
        assertThat(result.deliveredSessions()).isEqualTo(1);
        assertThat(result.failedSessions()).isEqualTo(2);
    }

    private static Notification notification() {
        Notification notification = new Notification();
        notification.setId(99L);
        notification.setUserId(1L);
        notification.setType(NotificationType.ALERT);
        notification.setTitle("title");
        notification.setContent("content");
        notification.setStatus(NotificationStatus.UNREAD);
        notification.setCreateTime(LocalDateTime.of(2026, 12, 10, 10, 15, 30));
        return notification;
    }
}
