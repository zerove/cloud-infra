package com.cloudinfra.notification.service;

import com.cloudinfra.api.notification.enums.NotificationStatus;
import com.cloudinfra.api.notification.enums.NotificationType;
import com.cloudinfra.notification.domain.Notification;
import com.cloudinfra.notification.domain.NotificationLog;
import com.cloudinfra.notification.domain.dto.NotificationSendRequest;
import com.cloudinfra.notification.mapper.NotificationDispatchMapper;
import com.cloudinfra.notification.mapper.NotificationLogMapper;
import com.cloudinfra.notification.service.channel.NotificationChannel;
import com.cloudinfra.notification.service.channel.impl.EmailChannel;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;

import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

@ExtendWith(MockitoExtension.class)
class NotificationDispatcherTest {

    @Mock
    private NotificationDispatchMapper dispatchMapper;

    @Mock
    private NotificationLogMapper logMapper;

    @Mock
    private NotificationRouter notificationRouter;

    private ExecutorService dispatchExecutor;
    private NotificationDispatcher dispatcher;
    private Notification notification;

    @BeforeEach
    void setUp() {
        dispatchExecutor = Executors.newSingleThreadExecutor();
        dispatcher = new NotificationDispatcher(dispatchMapper, logMapper, notificationRouter, dispatchExecutor);
        notification = new Notification();
        notification.setId(1L);
        notification.setUserId(2L);
        notification.setTitle("title");
        notification.setContent("content");
        notification.setType(NotificationType.SYSTEM);
        notification.setStatus(NotificationStatus.UNREAD);
        notification.setChannels("email");
        when(dispatchMapper.findById(1L)).thenReturn(notification);
    }

    @AfterEach
    void tearDown() {
        dispatchExecutor.shutdownNow();
    }

    @Test
    void supportedChannelSuccessIsLoggedAndDispatched() {
        route(channel("custom", () -> { }));

        dispatcher.dispatch(1L);

        NotificationLog log = captureSingleLog();
        assertThat(log.getChannelCode()).isEqualTo("custom");
        assertThat(log.getStatus()).isEqualTo("SUCCESS");
        assertThat(log.getErrorMessage()).isNull();
        verify(dispatchMapper).markDispatched(1L);
        verify(dispatchMapper, never()).releaseDispatchClaim(1L);
        verify(dispatchMapper, never()).markDispatchFailed(1L);
    }

    @Test
    void realChannelFailureIsLoggedAndReleasedForRetry() {
        route(channel("custom", () -> {
            throw new IllegalStateException("boom");
        }));

        dispatcher.dispatch(1L);

        NotificationLog log = captureSingleLog();
        assertThat(log.getChannelCode()).isEqualTo("custom");
        assertThat(log.getStatus()).isEqualTo("FAIL");
        assertThat(log.getErrorMessage()).isEqualTo("boom");
        verify(dispatchMapper).releaseDispatchClaim(1L);
        verify(dispatchMapper, never()).markDispatched(1L);
        verify(dispatchMapper, never()).markDispatchFailed(1L);
    }

    @Test
    void unsupportedChannelIsNotLoggedAsSuccessAndDoesNotRetry() {
        route(new EmailChannel());

        dispatcher.dispatch(1L);

        NotificationLog log = captureSingleLog();
        assertThat(log.getChannelCode()).isEqualTo("email");
        assertThat(log.getStatus()).isEqualTo("UNSUPPORTED");
        assertThat(log.getStatus()).isNotEqualTo("SUCCESS");
        assertThat(log.getErrorMessage()).contains("no real email provider");
        verify(dispatchMapper).markDispatchFailed(1L);
        verify(dispatchMapper, never()).markDispatched(1L);
        verify(dispatchMapper, never()).releaseDispatchClaim(1L);
    }

    @Test
    void unsupportedChannelsAreNamedAccuratelyInLogs() {
        route(new EmailChannel());

        dispatcher.dispatch(1L);

        ArgumentCaptor<NotificationLog> captor = ArgumentCaptor.forClass(NotificationLog.class);
        verify(logMapper).insert(captor.capture());
        assertThat(captor.getValue().getStatus()).isEqualTo("UNSUPPORTED");
        assertThat(captor.getValue().getErrorMessage()).contains("Email channel is not configured");
    }

    @Test
    void partialSuccessWithUnsupportedChannelIsDispatchedWithoutRepeatingSuccessfulChannel() {
        route(channel("custom", () -> { }), new EmailChannel());

        dispatcher.dispatch(1L);

        ArgumentCaptor<NotificationLog> captor = ArgumentCaptor.forClass(NotificationLog.class);
        verify(logMapper, times(2)).insert(captor.capture());
        assertThat(captor.getAllValues())
            .extracting(NotificationLog::getStatus)
            .containsExactlyInAnyOrder("SUCCESS", "UNSUPPORTED");
        assertThat(captor.getAllValues())
            .extracting(NotificationLog::getChannelCode)
            .containsExactlyInAnyOrder("custom", "email");
        verify(dispatchMapper).markDispatched(1L);
        verify(dispatchMapper, never()).releaseDispatchClaim(1L);
        verify(dispatchMapper, never()).markDispatchFailed(1L);
    }

    @Test
    void partialSuccessWithRetryableFailureReleasesPendingRetry() {
        route(
            channel("custom-success", () -> { }),
            channel("custom-failed", () -> {
                throw new IllegalStateException("boom");
            })
        );

        dispatcher.dispatch(1L);

        ArgumentCaptor<NotificationLog> captor = ArgumentCaptor.forClass(NotificationLog.class);
        verify(logMapper, times(2)).insert(captor.capture());
        assertThat(captor.getAllValues())
            .extracting(NotificationLog::getStatus)
            .containsExactlyInAnyOrder("SUCCESS", "FAIL");
        verify(dispatchMapper).releaseDispatchClaim(1L);
        verify(dispatchMapper, never()).markDispatched(1L);
        verify(dispatchMapper, never()).markDispatchFailed(1L);
    }

    @Test
    void partialSessionDeliveryIsNotLoggedAsSuccess() {
        route(sessionChannel(List.of(
            new NotificationChannel.SessionSendResult("session-1", true, null),
            new NotificationChannel.SessionSendResult("session-2", false, "boom")
        )));

        dispatcher.dispatch(1L);

        NotificationLog log = captureSingleLog();
        assertThat(log.getStatus()).isEqualTo("PARTIAL");
        assertThat(log.getStatus()).isNotEqualTo("SUCCESS");
        assertThat(log.getErrorMessage())
            .contains("attempted=2", "delivered=1", "failed=1", "session-1", "session-2", "boom");
        verify(dispatchMapper).markDispatched(1L);
        verify(dispatchMapper, never()).markDispatchFailed(1L);
    }

    @Test
    void failedSessionDeliveryIsLoggedAsFailedAndRetryable() {
        route(sessionChannel(List.of(
            new NotificationChannel.SessionSendResult("session-1", false, "boom")
        )));

        dispatcher.dispatch(1L);

        assertThat(captureSingleLog().getStatus()).isEqualTo("FAIL");
        verify(dispatchMapper).releaseDispatchClaim(1L);
        verify(dispatchMapper, never()).markDispatched(1L);
    }

    @Test
    void noActiveSessionIsLoggedAsSkippedAndTerminalFailure() {
        route(sessionChannel(List.of()));

        dispatcher.dispatch(1L);

        NotificationLog log = captureSingleLog();
        assertThat(log.getStatus()).isEqualTo("SKIPPED");
        assertThat(log.getErrorMessage()).contains("attempted=0", "delivered=0", "failed=0");
        verify(dispatchMapper).markDispatchFailed(1L);
        verify(dispatchMapper, never()).markDispatched(1L);
        verify(dispatchMapper, never()).releaseDispatchClaim(1L);
    }

    @Test
    void retryAttemptsOnlyFailedChannelsAndPreservesSuccessfulAndUnsupportedChannels() {
        NotificationLog success = historyLog(1L, "custom-success", "SUCCESS");
        NotificationLog failed = historyLog(2L, "custom-failed", "FAIL");
        NotificationLog unsupported = historyLog(3L, "custom-unsupported", "UNSUPPORTED");
        when(logMapper.selectList(any())).thenReturn(List.of(success, failed, unsupported));

        route(
            channel("custom-success", () -> {
                throw new IllegalStateException("must not retry success");
            }),
            channel("custom-failed", () -> { }),
            channel("custom-unsupported", () -> {
                throw new IllegalStateException("must not retry unsupported");
            })
        );

        dispatcher.dispatch(1L);

        ArgumentCaptor<NotificationLog> inserted = ArgumentCaptor.forClass(NotificationLog.class);
        verify(logMapper).insert(inserted.capture());
        assertThat(inserted.getValue().getChannelCode()).isEqualTo("custom-failed");
        assertThat(inserted.getValue().getStatus()).isEqualTo("SUCCESS");
        verify(dispatchMapper).markDispatched(1L);
        verify(dispatchMapper, never()).releaseDispatchClaim(1L);
        verify(dispatchMapper, never()).markDispatchFailed(1L);
    }

    @Test
    void retryWithLatestUnsupportedDoesNotRetryFailedHistoryForSameChannel() {
        NotificationLog failed = historyLog(1L, "custom", "FAIL");
        NotificationLog unsupported = historyLog(2L, "custom", "UNSUPPORTED");
        when(logMapper.selectList(any())).thenReturn(List.of(failed, unsupported));

        route(channel("custom", () -> {
            throw new IllegalStateException("must not retry terminal unsupported");
        }));

        dispatcher.dispatch(1L);

        verify(logMapper, never()).insert(any(NotificationLog.class));
        verify(dispatchMapper).markDispatchFailed(1L);
        verify(dispatchMapper, never()).markDispatched(1L);
        verify(dispatchMapper, never()).releaseDispatchClaim(1L);
    }

    @Test
    void retryWithLatestFailureAfterEarlierSuccessRetriesBecauseFailureIsLatest() {
        NotificationLog success = historyLog(1L, "custom", "SUCCESS");
        NotificationLog failed = historyLog(2L, "custom", "FAIL");
        when(logMapper.selectList(any())).thenReturn(List.of(success, failed));

        route(channel("custom", () -> { }));

        dispatcher.dispatch(1L);

        ArgumentCaptor<NotificationLog> inserted = ArgumentCaptor.forClass(NotificationLog.class);
        verify(logMapper).insert(inserted.capture());
        assertThat(inserted.getValue().getChannelCode()).isEqualTo("custom");
        verify(dispatchMapper).markDispatched(1L);
    }

    private NotificationLog historyLog(Long id, String channelCode, String status) {
        NotificationLog log = new NotificationLog();
        log.setId(id);
        log.setNotificationId(1L);
        log.setChannelCode(channelCode);
        log.setStatus(status);
        return log;
    }

    private void route(NotificationChannel... channels) {
        when(notificationRouter.route(any(NotificationSendRequest.class))).thenReturn(List.of(channels));
    }

    private NotificationLog captureSingleLog() {
        ArgumentCaptor<NotificationLog> captor = ArgumentCaptor.forClass(NotificationLog.class);
        verify(logMapper).insert(captor.capture());
        return captor.getValue();
    }

    private static NotificationChannel sessionChannel(List<NotificationChannel.SessionSendResult> sessionResults) {
        return new NotificationChannel() {
            @Override
            public String getChannelCode() {
                return "websocket";
            }

            @Override
            public void send(Long userId, String title, String content) {
                // sendWithResult is the tested seam
            }

            @Override
            public SendResult sendWithResult(com.cloudinfra.notification.domain.Notification notification) {
                return SendResult.fromSessionResults(sessionResults);
            }
        };
    }

    private static NotificationChannel channel(String code, Runnable send) {
        return new NotificationChannel() {
            @Override
            public String getChannelCode() {
                return code;
            }

            @Override
            public void send(Long userId, String title, String content) {
                send.run();
            }
        };
    }
}
