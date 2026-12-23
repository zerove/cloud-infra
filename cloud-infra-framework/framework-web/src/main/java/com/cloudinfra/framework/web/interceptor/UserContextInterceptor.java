package com.cloudinfra.framework.web.interceptor;

import com.cloudinfra.common.context.UserContext;
import com.cloudinfra.common.core.domain.model.LoginUser;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.web.servlet.HandlerInterceptor;

/**
 * 用户上下文传播拦截器（仅日志/审计用途，非鉴权来源）。
 *
 * <p>从已验签的 Spring Security {@link Authentication} 中提取身份，写入
 * {@link UserContext}（ThreadLocal）与 request attribute。
 * 不再信任原始 {@code X-User-Id}/{@code X-User-Name} 请求头，避免未验签头污染
 * Web 日志、审计日志和 MyBatis 审计字段。</p>
 */
public class UserContextInterceptor implements HandlerInterceptor {

    @Override
    public boolean preHandle(HttpServletRequest request, HttpServletResponse response, Object handler) {
        Authentication authentication = SecurityContextHolder.getContext().getAuthentication();
        if (authentication == null || !authentication.isAuthenticated()) {
            return true;
        }
        Object principal = authentication.getPrincipal();
        if (!(principal instanceof LoginUser loginUser)) {
            return true;
        }

        if (loginUser.getUserId() != null) {
            String userId = String.valueOf(loginUser.getUserId());
            UserContext.set("userId", userId);
            request.setAttribute("userId", loginUser.getUserId());
        }
        if (loginUser.getUsername() != null) {
            UserContext.set("username", loginUser.getUsername());
            request.setAttribute("username", loginUser.getUsername());
        }
        return true;
    }

    @Override
    public void afterCompletion(HttpServletRequest request, HttpServletResponse response, Object handler, Exception ex) {
        UserContext.clear();
    }

}