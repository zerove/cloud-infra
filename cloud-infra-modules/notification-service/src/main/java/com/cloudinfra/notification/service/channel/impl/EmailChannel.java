package com.cloudinfra.notification.service.channel.impl;

import com.cloudinfra.notification.service.channel.ChannelUnsupportedException;
import com.cloudinfra.notification.service.channel.NotificationChannel;
import org.springframework.stereotype.Component;

@Component
public class EmailChannel implements NotificationChannel {

    @Override
    public String getChannelCode() {
        return "email";
    }

    @Override
    public int getPriority() {
        return 20;
    }

    @Override
    public boolean supportsHtml() {
        return true;
    }

    @Override
    public void send(Long userId, String title, String content) {
        throw new ChannelUnsupportedException(
            "Email channel is not configured: no real email provider is available");
    }
}
