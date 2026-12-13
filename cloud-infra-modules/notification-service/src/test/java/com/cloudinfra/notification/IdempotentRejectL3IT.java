package com.cloudinfra.notification;

import com.cloudinfra.common.core.annotation.Idempotent;
import com.cloudinfra.common.core.exception.GlobalException;
import com.cloudinfra.framework.web.aspect.IdempotentAspect;
import com.cloudinfra.framework.web.idempotency.IdempotencyStore;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.aspectj.lang.ProceedingJoinPoint;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Assertions;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.mockito.Mockito;
import org.springframework.data.redis.connection.lettuce.LettuceConnectionFactory;
import org.springframework.data.redis.core.RedisTemplate;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.web.context.request.RequestContextHolder;
import org.springframework.web.context.request.ServletRequestAttributes;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.utility.DockerImageName;

import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * M6-02 Phase1 L3: @Idempotent(REJECT) 防抖, 真实 IdempotentAspect + 真实 IdempotencyStore + 真实 Redis
 * (Testcontainers redis:7-alpine). `@IdempotentAspect.around` + `@Idempotent(REJECT)`, `redisTemplate.opsForValue().setIfAbsent`;
 * NOT @SpringBootTest web; NOT @PreAuthorize; NOT @EnableWebSecurity; NOT @GlobalExceptionHandler; NOT @IdempotentAutoConfiguration
 * (@IdempotentOptInTest 已核 @ConditionalOnProperty matchIfMissing=false + @ConditionalOnMissingBean + @IdempotentAspect 非 @Component + P0-2);
 * NOT mock setIfAbsent (本测试用真实 Redis); NOT 直调业务绕过 `@IdempotentAspect`; NOT @Idempotent(REPLAY); NOT register; NOT 假成功;
 * `@Idempotent applied=1 on `/notification/send` (notification-service, cloud-infra.idempotent.enabled=true) 已另外核 + notification 86 + CI + E2E.
 *
 * 证据: 窗口内第二次 `@Idempotent(REJECT)` 拒 `GlobalException`, 业务只执行一次, `setIfAbsent`, `@AfterEach` 还原 + 清 key.
 * 负向对照: @IdempotentOptInTest + quick_audit --self-test-station1; 本测试第二次被拒 (若 @IdempotentAspect 未接上则会执行两次).
 *
 * <p><b>2026-12-12 升格记录</b>: 本用例只守机制面 (mock 注解直驱切面), 删控制器注解它仍全绿。
 * 升格 🟢 另需反射守护 `NotificationSendIdempotentWiringTest` (应用面) 与端点触发
 * `NotificationSendIdempotentTriggerIT` (真实 HTTP 全链路, 删注解即红)。三者齐备后
 * M6-02 于 2026-12-12 升格, 口径同步至 ROADMAP / AGENTS / quick_audit。</p>
 */
@Testcontainers
class IdempotentRejectL3IT {

    @Container
    static GenericContainer<?> redis = new GenericContainer<>(DockerImageName.parse("redis:7-alpine"))
        .withExposedPorts(6379)
        .withStartupTimeout(java.time.Duration.ofMinutes(3));

    RedisTemplate<String, Object> redisTemplate;
    LettuceConnectionFactory connectionFactory;
    IdempotentAspect aspect;
    Idempotent annotation;
    AtomicInteger count = new AtomicInteger();
    ProceedingJoinPoint joinPoint;

    @BeforeEach
    void setUp() throws Throwable {
        connectionFactory = new LettuceConnectionFactory(redis.getHost(), redis.getMappedPort(6379));
        connectionFactory.afterPropertiesSet();
        redisTemplate = new RedisTemplate<>();
        redisTemplate.setConnectionFactory(connectionFactory);
        redisTemplate.afterPropertiesSet();

        IdempotencyStore store = new IdempotencyStore(redisTemplate, new ObjectMapper().findAndRegisterModules());
        aspect = new IdempotentAspect(redisTemplate, store, new ObjectMapper().findAndRegisterModules());

        annotation = Mockito.mock(Idempotent.class);
        Mockito.when(annotation.mode()).thenReturn(Idempotent.Mode.REJECT);
        Mockito.when(annotation.expireSeconds()).thenReturn(10);
        Mockito.when(annotation.message()).thenReturn("请求过于频繁，请稍后再试");
        Mockito.when(annotation.keyHeader()).thenReturn("Idempotency-Key");
        Mockito.when(annotation.storeResponse()).thenReturn(true);

        MockHttpServletRequest request = new MockHttpServletRequest("POST", "/notification/send");
        request.setContent("{\"userId\":1}".getBytes(StandardCharsets.UTF_8));
        RequestContextHolder.setRequestAttributes(new ServletRequestAttributes(request));

        count.set(0);
        joinPoint = Mockito.mock(ProceedingJoinPoint.class);
        Mockito.when(joinPoint.proceed()).thenAnswer(inv -> { count.incrementAndGet(); return "ok"; });

        var keys = redisTemplate.keys("idempotency:*");
        if (keys != null && !keys.isEmpty()) redisTemplate.delete(keys);
    }

    @AfterEach
    void restore() {
        RequestContextHolder.resetRequestAttributes();
        try {
            if (redisTemplate != null) {
                var keys = redisTemplate.keys("idempotency:*");
                if (keys != null && !keys.isEmpty()) redisTemplate.delete(keys);
            }
        } finally {
            if (connectionFactory != null) connectionFactory.destroy();
        }
    }

    @Test
    void secondCallInWindowIsRejected_andOnlyOneBusinessInvocation() throws Throwable {
        Object first = aspect.around(joinPoint, annotation); // first in window -> proceed
        Assertions.assertEquals("ok", first);

        Assertions.assertThrows(GlobalException.class, () -> {
            try {
                aspect.around(joinPoint, annotation); // second in window -> setIfAbsent FALSE -> GlobalException, no fake success
            } catch (GlobalException e) { throw e; }
              catch (Throwable t) { throw new RuntimeException(t); }
        });

        Assertions.assertEquals(1, count.get()); // business executed exactly once
    }
}
