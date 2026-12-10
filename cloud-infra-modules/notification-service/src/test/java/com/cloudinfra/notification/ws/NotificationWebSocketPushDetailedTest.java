package com.cloudinfra.notification.ws;

import com.cloudinfra.notification.service.channel.NotificationChannel.SessionSendResult;
import jakarta.websocket.RemoteEndpoint;
import jakarta.websocket.Session;
import org.junit.jupiter.api.Test;

import java.lang.reflect.Field;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.doThrow;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class NotificationWebSocketPushDetailedTest {

    @Test
    void perSessionFailureDoesNotPreventOtherSessionsAndReturnsIndividualResults() throws Exception {
        Map<Long, Set<Session>> sessions = sessions();
        sessions.clear();

        Session failed = session("session-failed", true);
        RemoteEndpoint.Basic failedRemote = remote(failed);
        doThrow(new IllegalStateException("invalid state"))
            .when(failedRemote).sendText(anyString());

        Session delivered = session("session-delivered", true);
        RemoteEndpoint.Basic deliveredRemote = remote(delivered);

        Set<Session> userSessions = ConcurrentHashMap.newKeySet();
        userSessions.add(failed);
        userSessions.add(delivered);
        sessions.put(1L, userSessions);

        try {
            List<SessionSendResult> results = NotificationWebSocketHandler.pushToUserDetailed(1L, Map.of("x", 1));

            assertThat(results).hasSize(2);
            assertThat(results).anyMatch(result ->
                "session-failed".equals(result.sessionId())
                    && !result.delivered()
                    && "invalid state".equals(result.errorMessage()));
            assertThat(results).anyMatch(result ->
                "session-delivered".equals(result.sessionId())
                    && result.delivered()
                    && result.errorMessage() == null);
            verify(deliveredRemote).sendText(anyString());
            verify(failed).close();
        } finally {
            sessions.clear();
        }
    }

    @Test
    void closedAndMissingSessionsAreReportedWithoutSending() throws Exception {
        Map<Long, Set<Session>> sessions = sessions();
        sessions.clear();

        assertThat(NotificationWebSocketHandler.pushToUserDetailed(1L, Map.of())).isEmpty();

        Session closed = session("session-closed", false);
        Set<Session> userSessions = ConcurrentHashMap.newKeySet();
        userSessions.add(closed);
        sessions.put(1L, userSessions);

        try {
            List<SessionSendResult> results = NotificationWebSocketHandler.pushToUserDetailed(1L, Map.of());

            assertThat(results).containsExactly(
                new SessionSendResult("session-closed", false, "session closed")
            );
            verify(closed, org.mockito.Mockito.never()).getBasicRemote();
        } finally {
            sessions.clear();
        }
    }

    @SuppressWarnings("unchecked")
    private static Map<Long, Set<Session>> sessions() throws ReflectiveOperationException {
        Field field = NotificationWebSocketHandler.class.getDeclaredField("sessions");
        field.setAccessible(true);
        return (Map<Long, Set<Session>>) field.get(null);
    }

    private static Session session(String id, boolean open) {
        Session session = mock(Session.class);
        when(session.getId()).thenReturn(id);
        when(session.isOpen()).thenReturn(open);
        return session;
    }

    private static RemoteEndpoint.Basic remote(Session session) {
        RemoteEndpoint.Basic remote = mock(RemoteEndpoint.Basic.class);
        when(session.getBasicRemote()).thenReturn(remote);
        return remote;
    }
}
