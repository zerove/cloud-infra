package com.cloudinfra.notification;

import com.cloudinfra.common.core.annotation.Idempotent;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

import java.lang.reflect.Method;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * 守护 {@code NotificationController.send} 的 {@code @Idempotent(REJECT)} 应用不被移除。
 *
 * <p><b>为什么需要这个测试</b> (2026-12-12 L3 负向对照补缺): {@code IdempotentRejectL3IT}
 * 用 mock 注解实例驱动真实切面+真实 Redis, 守的是机制面 (切面第二调用拒); 把控制器上的
 * 注解删掉它仍全绿 —— 「机制存在 != 机制在应用」。本测试以反射断言端点方法上的注解与模式,
 * 删除或改模式即红, 与 L3 证据合起来满足三证据后方可升格 {@code 🟢}。</p>
 */
class NotificationSendIdempotentWiringTest {

    @Test
    @DisplayName("send 方法带 @Idempotent(REJECT)")
    void sendMethodCarriesRejectIdempotent() throws Exception {
        Method send = com.cloudinfra.notification.controller.NotificationController.class
            .getMethod("send", com.cloudinfra.api.notification.dto.NotificationRequest.class);

        Idempotent annotation = send.getAnnotation(Idempotent.class);
        assertThat(annotation)
            .as("NotificationController.send 缺少 @Idempotent —— REJECT 防抖未生效, "
                + "IdempotentRejectL3IT 只守切面机制不受此影响, 须靠本守护拦回归")
            .isNotNull();
        assertThat(annotation.mode())
            .as("@Idempotent 模式须为 REJECT (REPLAY 在本端点无客户端键, 会变成假成功)")
            .isEqualTo(Idempotent.Mode.REJECT);
    }
}
