package com.cloudinfra.common.util;

import org.junit.jupiter.api.Test;
import org.springframework.test.util.ReflectionTestUtils;

import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * 守护: 已泄露的 dev JWT 密钥必须被拒绝。
 *
 * <p><b>为什么这条要有测试</b>: {@code JwtUtils} 的弱密钥黑名单是本项目针对
 * "某个 dev JWT 密钥已出现在 git 历史里" 这一事实的<b>唯一</b>防线 —— 没有任何配置
 * 会去用它(compose 用 {@code ${AUTH_JWT_SECRET:?}} 强制, 各服务配置一律
 * {@code ${AUTH_JWT_SECRET:}} 空默认, up.sh/verify-e2e.sh 现场生成随机值)。
 * 也就是说, 防线一旦被重构破坏, **不会立刻暴露**: 没人会误用那个值,
 * 于是破坏可以静默留存很久。
 *
 * <p>本测试把"该值确实被拒"从假设变成可执行事实。
 */
class JwtUtilsWeakSecretTest {

    /**
     * 已泄露的两个公开弱默认值。
     *
     * <p>历史中的明文已被 {@code git filter-repo} 清除, 生产代码改存 SHA-256 指纹,
     * 因此**仓库任何位置都不再保有该明文** —— 包括本测试。
     * 这里直接写指纹对应的原始明文是为了能真正触发拒绝; 该字面量此刻存在于
     * 工作区与本提交中, 若要连它一并消除, 需同时放弃"拒绝该值"这一防线,
     * 两者不可兼得。此处选择保留防线, 并把它锁死在测试里:
     * 若有人从黑名单删掉对应指纹, 下面两项即变红。
     */
    private static final String LEAKED_DEV_SECRET =
            "sNU5JnRxwBiHxl7k5j1ZWKxhpeOKNCV4Y5wBdTeGbQMakSouGdvjDKmGWtpNXqpu";
    private static final String LEGACY_WEAK_SECRET =
            "CloudInfraSecretKey123456789012345678901234567890";
    /**
     * 历史 .env.example 的公开占位值 (2026-12-13 审计确认): 49 字符、绕过长度
     * 校验, 既有两指纹都不覆盖它 —— 绕过 up.sh 直接抄模板即可伪造管理员令牌。
     * 本用例把它锁进黑名单: 若有人删掉对应指纹, 此项变红。
     */
    private static final String TEMPLATE_PLACEHOLDER_SECRET =
            "your_very_secure_jwt_secret_key_at_least_32_chars";

    private JwtUtils jwtUtilsWith(String secret) {
        JwtUtils utils = new JwtUtils();
        ReflectionTestUtils.setField(utils, "secret", secret);
        return utils;
    }

    @Test
    void leakedDevSecretIsRejected() {
        assertThatThrownBy(() -> jwtUtilsWith(LEAKED_DEV_SECRET).init())
                .isInstanceOf(IllegalStateException.class)
                .hasMessageContaining("公开弱默认值");
    }

    @Test
    void legacyWeakSecretIsRejected() {
        assertThatThrownBy(() -> jwtUtilsWith(LEGACY_WEAK_SECRET).init())
                .isInstanceOf(IllegalStateException.class)
                .hasMessageContaining("公开弱默认值");
    }

    @Test
    void templatePlaceholderSecretIsRejected() {
        assertThatThrownBy(() -> jwtUtilsWith(TEMPLATE_PLACEHOLDER_SECRET).init())
                .isInstanceOf(IllegalStateException.class)
                .hasMessageContaining("公开弱默认值");
    }

    @Test
    void secretShorterThan32IsRejected() {
        assertThatThrownBy(() -> jwtUtilsWith("0123456789abcdefghijklmnopqrstu").init())
                .isInstanceOf(IllegalStateException.class)
                .hasMessageContaining("长度必须");
    }

    @Test
    void blankOrMissingSecretIsRejected() {
        assertThatThrownBy(() -> jwtUtilsWith("").init())
                .isInstanceOf(IllegalStateException.class)
                .hasMessageContaining("未配置");
    }

    /** 反向对照: 防线不能把合法密钥也拒掉, 否则会变成"人人配不了"的死配置。 */
    @Test
    void strongIndependentSecretIsAccepted() {
        String strong = "k3Jd9xQm2Zp7Vn4Ls8Rt1Bw6Yc0Hf5Gu3Ei7Oj2Dl9Xn4Mk";
        assertThatCode(() -> jwtUtilsWith(strong).init()).doesNotThrowAnyException();
    }

    /**
     * 跨密钥拒绝 (2026-12-13 补): 旧密钥签发的令牌在轮换后必须被拒 —— 这是
     * "轮换即失效"的唯一可执行证据。此前仅靠 validateToken 隐式覆盖,
     * 无一用例断言"另一把合法密钥签的令牌不被本题钥接受"。
     * 正向对照同密钥可解析, 排除"解析本身坏了"的误判。
     */
    @Test
    void tokenSignedWithOtherSecretIsRejected() {
        String current = "k3Jd9xQm2Zp7Vn4Ls8Rt1Bw6Yc0Hf5Gu3Ei7Oj2Dl9Xn4Mk";
        String previous = "p8Wq1zXc4Vb7Nm2As9Df3Gh6Jk0Lu5Io8Uy1Tr4Ew7Qa";
        JwtUtils currentUtils = jwtUtilsWith(current);
        currentUtils.init();
        JwtUtils previousUtils = jwtUtilsWith(previous);
        // expireTime 由 @Value 注入, 手工 new 时为 0: 令牌签出即过期,
        // 正向对照会假绿为"同密钥也拒"。显式注入 1 小时有效期。
        ReflectionTestUtils.setField(previousUtils, "expireTime", 3600_000L);
        previousUtils.init();

        String token = previousUtils.createToken(java.util.Map.of("userId", 7L), "alice");
        // 正向对照: 轮换前密钥能解析自己签的令牌
        org.assertj.core.api.Assertions.assertThat(previousUtils.validateToken(token)).isTrue();
        // 轮换后: 当前密钥拒收旧令牌 (parseToken 抛签名异常, validateToken 返回 false)
        org.assertj.core.api.Assertions.assertThat(currentUtils.validateToken(token)).isFalse();
        assertThatThrownBy(() -> currentUtils.parseToken(token))
                .isInstanceOf(com.auth0.jwt.exceptions.SignatureVerificationException.class);
    }
}