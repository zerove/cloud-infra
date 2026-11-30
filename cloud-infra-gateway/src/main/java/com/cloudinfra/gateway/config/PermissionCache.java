package com.cloudinfra.gateway.config;

import org.springframework.stereotype.Component;

/**
 * 网关权限缓存组件。
 *
 * <p>用于缓存已解析的权限信息, 避免每次请求重复计算。当前以轻量占位实现暴露
 * 一个可注入的 {@code @Component}; 权限判定仍由下游 RBAC 完成。</p>
 */
@Component
public class PermissionCache {
}
