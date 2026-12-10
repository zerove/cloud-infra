package com.cloudinfra.notification.service.channel;

/**
 * 通知渠道已注册，但当前没有可用的真实投递实现或 provider 配置。
 */
public class ChannelUnsupportedException extends RuntimeException {

    private static final long serialVersionUID = 1L;

    public ChannelUnsupportedException(String message) {
        super(message);
    }
}
