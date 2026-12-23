package com.cloudinfra.common.core.exception;

import lombok.Getter;
import java.io.Serializable;

/**
 * 基础业务异常类
 * 所有自定义业务异常均继承此类
 */
@Getter
public abstract class BaseException extends RuntimeException implements Serializable {
    private static final long serialVersionUID = 1L;
    private final Integer code;
    private final String errorCode;
    private final int suggestedHttpStatus;

    public BaseException(Integer code, String errorCode, String message) {
        super(message);
        this.code = code;
        this.errorCode = errorCode;
        this.suggestedHttpStatus = 500;
    }

    /**
     * 带原始异常的构造器。
     *
     * <p>业务异常由底层异常转换而来时 (如反序列化失败、调用失败), 此前只能丢掉 cause ——
     * 结果是"用户看到友好提示, 排查时没有任何线索"。加上这条路径后, 调用方可以在转成
     * 业务错误的同时保留完整堆栈。</p>
     */
    public BaseException(Integer code, String errorCode, String message, Throwable cause) {
        super(message, cause);
        this.code = code;
        this.errorCode = errorCode;
        this.suggestedHttpStatus = 500;
    }

    public BaseException(ErrorCode errorCode, String message) {
        super(message);
        this.code = errorCode.getCode();
        this.errorCode = errorCode.name();
        this.suggestedHttpStatus = errorCode.getHttpStatus();
    }

    public BaseException(ErrorCode errorCode) {
        this(errorCode, errorCode.getMessage());
    }

    public BaseException(String message) {
        this(500, "SYSTEM_ERROR", message);
    }

    /**
     * 获取建议的 HTTP 状态码
     * 默认按构造来源推导；ErrorCode 构造时返回其语义状态码。
     */
    public int getSuggestedHttpStatus() {
        return suggestedHttpStatus;
    }
}
