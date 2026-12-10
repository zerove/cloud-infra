package com.cloudinfra.notification.service.channel.impl;

import com.cloudinfra.notification.domain.Notification;
import com.cloudinfra.notification.service.channel.NotificationChannel;
import org.springframework.stereotype.Component;

import java.util.HashMap;
import java.util.Map;

import static com.cloudinfra.notification.ws.NotificationWebSocketHandler.pushToUser;
import static com.cloudinfra.notification.ws.NotificationWebSocketHandler.pushToUserDetailed;

@Component
public class WebSocketChannel implements NotificationChannel {

    @Override
    public String getChannelCode() {
        return "websocket";
    }

    @Override
    public int getPriority() {
        return 50;
    }

    @Override
    public boolean supportsHtml() {
        return true;
    }

    @Override
    public void send(Long userId, String title, String content) {
        Map<String, Object> payload = new HashMap<>();
        payload.put("title", title == null ? "" : title);
        payload.put("content", content == null ? "" : content);
        pushToUser(userId, payload);
    }

    @Override
    public SendResult sendWithResult(Notification notification) {
        return SendResult.fromSessionResults(
            pushToUserDetailed(notification.getUserId(), payload(notification))
        );
    }

    /** 与原 NotificationServiceImpl WebSocket 推送保持相同 payload。 */
    private static Map<String, Object> payload(Notification notification) {
        Map<String, Object> payload = new HashMap<>();
        payload.put("id", notification.getId() == null ? "" : notification.getId());
        payload.put("type", notification.getType() == null ? "" : notification.getType().name());
        payload.put("title", notification.getTitle() == null ? "" : notification.getTitle());
        payload.put("content", notification.getContent() == null ? "" : notification.getContent());
        payload.put("status", notification.getStatus() == null ? "" : notification.getStatus().name());
        payload.put("createTime", notification.getCreateTime() == null
            ? ""
            : notification.getCreateTime().toString());
        return payload;
    }
}
