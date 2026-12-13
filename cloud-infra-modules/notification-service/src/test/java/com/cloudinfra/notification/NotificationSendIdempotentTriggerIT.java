package com.cloudinfra.notification;

import com.cloudinfra.api.notification.enums.NotificationType;
import com.cloudinfra.common.core.domain.Result;
import com.cloudinfra.notification.domain.dto.NotificationSendRequest;
import com.cloudinfra.notification.mapper.NotificationMapper;
import com.cloudinfra.notification.service.INotificationService;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.mockito.Mockito;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.boot.test.web.server.LocalServerPort;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Primary;
import org.springframework.core.ParameterizedTypeReference;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.http.MediaType;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.reactive.server.WebTestClient;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.containers.PostgreSQLContainer;
import org.testcontainers.containers.RabbitMQContainer;
import org.testcontainers.containers.wait.strategy.Wait;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.utility.DockerImageName;

import java.time.Duration;
import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * M6-02 L3 端点触发证据 (2026-12-12 补)：真实 HTTP → 真实 Controller →
 * 真实 {@code IdempotentAspect}（经 starter 自动配置装配）→ 真实 Redis（容器）→ 业务。
 *
 * <p><b>为什么需要这个测试</b>：{@code IdempotentRejectL3IT} 用 mock 注解实例直驱切面，
 * 守的是机制面；删掉控制器上的注解它仍全绿。反射守护
 * {@code NotificationSendIdempotentWiringTest} 守的是应用面（注解存在）。
 * 本用例守触发面：同请求体连发两次，窗口内第二次必须被拒且业务只执行一次。
 * 删注解 / 关开关 / 切面未装配任一发生，本用例都会红。</p>
 *
 * <p><b>鉴别力</b>：无幂等时两次都返成功且业务执行 2 次；有幂等时第二次被拒
 * （{@code GlobalException} 经全局兜底为 HTTP 500 / 业务码 1000，或被显式映射为 400，
 * 两种形态都算「被拒」），业务执行 1 次。HTTP 状态不对第二次单独苛求，
 * 业务次数是判别核心。</p>
 */
@Testcontainers
@SpringBootTest(classes = {NotificationTestApplication.class, NotificationServiceIntegrationTest.TestSecurityConfig.class, NotificationSendIdempotentTriggerIT.CountingServiceConfig.class},
        webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = {
        "spring.cloud.nacos.config.enabled=false",
        "spring.cloud.nacos.discovery.enabled=false",
        "spring.cloud.nacos.config.import-check.enabled=false",
        "spring.flyway.enabled=true",
        "spring.main.allow-bean-definition-overriding=true",
        "cloud-infra.config-validation.enabled=false",
        // 幂等开关：本用例的前提就是它开着（与部署态 notification-service.yaml 一致）
        "cloud-infra.idempotent.enabled=true"
})
@ActiveProfiles("test")
class NotificationSendIdempotentTriggerIT {

    /** 仅计数、不落库：业务被调用的次数即证据本体。 */
    @TestConfiguration
    static class CountingServiceConfig {
        @Bean
        @Primary
        INotificationService countingNotificationService() {
            INotificationService mock = Mockito.mock(INotificationService.class);
            Mockito.doAnswer(inv -> {
                inv.getArgument(0, NotificationSendRequest.class);
                return null;
            }).when(mock).sendNotification(Mockito.any(NotificationSendRequest.class));
            return mock;
        }
    }

    @Container
    static PostgreSQLContainer<?> postgres = new PostgreSQLContainer<>("postgres:16-alpine")
            .withDatabaseName("cloud_infra")
            .withUsername("postgres")
            .withPassword("password")
            .withStartupTimeout(Duration.ofMinutes(2));

    @Container
    static GenericContainer<?> redis = new GenericContainer<>(DockerImageName.parse("redis:7-alpine"))
            .withExposedPorts(6379)
            .withStartupTimeout(Duration.ofMinutes(2));

    @Container
    static RabbitMQContainer rabbitmq = new RabbitMQContainer("rabbitmq:3.13-management-alpine")
            .waitingFor(Wait.forLogMessage(".*Server startup complete.*", 1)
                    .withStartupTimeout(Duration.ofSeconds(180)));

    @LocalServerPort
    private int port;

    @Autowired
    private INotificationService notificationService;

    @Autowired
    private NotificationMapper notificationMapper;

    @Autowired
    private StringRedisTemplate redisTemplate;

    private WebTestClient client;

    @DynamicPropertySource
    static void configureProperties(DynamicPropertyRegistry registry) {
        registry.add("spring.datasource.url", postgres::getJdbcUrl);
        registry.add("spring.datasource.username", postgres::getUsername);
        registry.add("spring.datasource.password", postgres::getPassword);
        registry.add("spring.datasource.driver-class-name", () -> "org.postgresql.Driver");
        registry.add("spring.data.redis.host", redis::getHost);
        registry.add("spring.data.redis.port", redis::getFirstMappedPort);
        registry.add("spring.rabbitmq.host", rabbitmq::getHost);
        registry.add("spring.rabbitmq.port", rabbitmq::getAmqpPort);
        registry.add("spring.rabbitmq.username", rabbitmq::getAdminUsername);
        registry.add("spring.rabbitmq.password", rabbitmq::getAdminPassword);
        registry.add("spring.rabbitmq.listener.simple.auto-startup", () -> "true");
        registry.add("spring.elasticsearch.uris", () -> "");
    }

    @BeforeEach
    void setUp() {
        Mockito.clearInvocations(notificationService);
        var lockKeys = redisTemplate.keys("idempotency:*");
        if (lockKeys != null && !lockKeys.isEmpty()) {
            redisTemplate.delete(lockKeys);
        }
        notificationMapper.delete(null);
        client = WebTestClient.bindToServer()
                .baseUrl("http://localhost:" + port)
                .defaultHeader("X-User-Id", "1")
                .defaultHeader("X-User-Name", "test_user")
                .responseTimeout(Duration.ofSeconds(30))
                .build();
    }

    @AfterEach
    void tearDown() {
        notificationMapper.delete(null);
    }

    @Test
    @DisplayName("窗口内同请求第二次被拒且业务只执行一次")
    void secondCallInWindowRejected_businessRunsOnce() {
        NotificationSendRequest body = new NotificationSendRequest(
                1L, "幂等触发测试", "内容", NotificationType.EMAIL,
                List.of("email"), null, null, null);

        // 第一次：成功（业务码 200）
        client.post().uri("/notification/send")
                .contentType(MediaType.APPLICATION_JSON)
                .bodyValue(body)
                .exchange()
                .expectStatus().isOk()
                .expectBody(new ParameterizedTypeReference<Result<Object>>() {})
                .consumeWith(r -> {
                    assertThat(r.getResponseBody()).isNotNull();
                    assertThat(r.getResponseBody().isSuccess()).isTrue();
                });

        Mockito.verify(notificationService, Mockito.times(1))
                .sendNotification(Mockito.any(NotificationSendRequest.class));

        // 第二次（同用户+同请求体，10s 窗口内）：必须被拒
        var second = client.post().uri("/notification/send")
                .contentType(MediaType.APPLICATION_JSON)
                .bodyValue(body)
                .exchange()
                .returnResult(new ParameterizedTypeReference<Result<Object>>() {});
        Result<Object> rejected = second.getResponseBody().blockFirst();
        // HTTP 500（兜底映射 1000）或业务码 400，都算被拒；
        // 唯独不能是 success=true 的重复成功。
        assertThat(rejected)
                .as("第二次调用响应体为空，HTTP status=%s", second.getStatus())
                .isNotNull();
        assertThat(rejected.isSuccess())
                .as("第二次调用不得到成功响应（假成功），实际 code=%s", rejected.getCode())
                .isFalse();
        assertThat(rejected.getCode())
                .as("第二次调用须为被拒码：400（显式映射）或 1000（全局兜底），实际 %s",
                        rejected.getCode())
                .isIn(400, 1000);

        // 业务只执行一次 —— 这是本用例的判别核心
        Mockito.verify(notificationService, Mockito.times(1))
                .sendNotification(Mockito.any(NotificationSendRequest.class));

        // mock 不落库，表里应为空（防真 bean 混入时误判）
        assertThat(notificationMapper.selectList(null))
                .as("计数替身不落库，表应为空")
                .isEmpty();
    }
}
