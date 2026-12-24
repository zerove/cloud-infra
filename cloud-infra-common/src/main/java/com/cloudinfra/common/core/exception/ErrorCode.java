package com.cloudinfra.common.core.exception;

import lombok.Getter;

@Getter
public enum ErrorCode {
    // 系统级错误 (1000-1999)
    SYSTEM_ERROR(1000, "系统内部错误，请稍后重试", 500),
    PARAM_ERROR(1001, "请求参数错误", 400),
    UNAUTHORIZED(1002, "认证失败，请重新登录", 401),
    FORBIDDEN(1003, "权限不足，无法访问", 403),
    NOT_FOUND(1004, "请求资源不存在", 404),
    NO_PERMISSION(1005, "无操作权限", 403),
    RESOURCE_NOT_FOUND(1006, "资源不存在", 404),
    RESOURCE_EXHAUSTED(1007, "资源耗尽，配额已用完", 429),
    CONCURRENT_CONFLICT(1008, "数据已被修改，请刷新重试", 409),
    DATA_CONFLICT(1009, "数据冲突，可能违反唯一约束或外键约束", 409);

    private final Integer code;
    private final String message;
    private final int httpStatus;

    ErrorCode(Integer code, String message, int httpStatus) {
        this.code = code;
        this.message = message;
        this.httpStatus = httpStatus;
    }
}
