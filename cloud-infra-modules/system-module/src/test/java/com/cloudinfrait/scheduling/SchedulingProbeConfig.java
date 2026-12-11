package com.cloudinfrait.scheduling;

import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

import java.util.concurrent.CountDownLatch;

/**
 * 调度触发探针 (2026-12-11 从 com.cloudinfra.system.SchedulingEnabledTest 迁出)。
 *
 * <p>迁出原因: 本类是静态嵌套 {@code @Configuration}, 源测试类在
 * {@code com.cloudinfra} 扫描包内时, 应用的 {@code @ComponentScan("com.cloudinfra")}
 * 会扫到它并注册其 {@code @EnableScheduling} 与每 50ms 触发的任务, 污染其余测试上下文
 * (AGENTS.md 测试夹具隔离节同型事故)。迁到 {@code com.cloudinfrait.*} 后生产扫描不可达。</p>
 */
@Configuration
@EnableScheduling
public class SchedulingProbeConfig {

    public static volatile CountDownLatch fired = new CountDownLatch(1);

    @Scheduled(fixedDelay = 50)
    void tick() {
        fired.countDown();
    }
}
