package com.cloudinfra.notification.service.channel.impl;

import com.cloudinfra.notification.service.channel.ChannelUnsupportedException;
import com.cloudinfra.notification.service.channel.NotificationChannel;
import org.springframework.stereotype.Component;

@Component
public class SmsChannel implements NotificationChannel {

    @Override
    public String getChannelCode() {
        return "sms";
    }

    @Override
    public int getPriority() {
        return 10; // 最高优先级
    }

    @Override
    public boolean supportsHtml() {
        return false;
    }

    @Override
    public void send(Long userId, String title, String content) {
        throw new ChannelUnsupportedException(
            "SMS channel is not configured: no real SMS provider is available");
    }
}
