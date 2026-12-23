package com.cloudinfra.framework.web.interceptor;

import com.cloudinfra.common.context.UserContext;
import com.cloudinfra.common.core.domain.model.LoginUser;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.core.context.SecurityContextHolder;

import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;

class UserContextInterceptorTest {

    private final UserContextInterceptor interceptor = new UserContextInterceptor();

    @AfterEach
    void cleanup() {
        SecurityContextHolder.clearContext();
        UserContext.clear();
    }

    @Test
    void shouldPopulateContextFromAuthenticatedLoginUser() throws Exception {
        LoginUser user = LoginUser.builder().userId(42L).username("alice").permissions(new java.util.HashSet<>()).build();
        SecurityContextHolder.getContext().setAuthentication(
                new UsernamePasswordAuthenticationToken(user, null, List.of()));

        MockHttpServletRequest request = new MockHttpServletRequest();
        request.addHeader("X-User-Id", "999"); // must NOT be trusted
        request.addHeader("X-User-Name", "mallory");

        boolean ok = interceptor.preHandle(request, new MockHttpServletResponse(), new Object());

        assertThat(ok).isTrue();
        assertThat(UserContext.get("userId")).isEqualTo("42");
        assertThat(UserContext.get("username")).isEqualTo("alice");
        assertThat(request.getAttribute("userId")).isEqualTo(42L);
        assertThat(request.getAttribute("username")).isEqualTo("alice");
    }

    @Test
    void shouldNotTrustRawHeadersWithoutAuthentication() throws Exception {
        MockHttpServletRequest request = new MockHttpServletRequest();
        request.addHeader("X-User-Id", "999");
        request.addHeader("X-User-Name", "mallory");

        interceptor.preHandle(request, new MockHttpServletResponse(), new Object());

        assertThat(UserContext.get("userId")).isNull();
        assertThat(UserContext.get("username")).isNull();
        assertThat(request.getAttribute("userId")).isNull();
    }

    @Test
    void shouldClearContextAfterCompletion() {
        UserContext.set("userId", "1");
        interceptor.afterCompletion(new MockHttpServletRequest(), new MockHttpServletResponse(), new Object(), null);
        assertThat(UserContext.get("userId")).isNull();
    }
}
