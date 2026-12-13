package com.cloudinfra.framework.web.config;

import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.annotation.Bean;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.core.task.AsyncTaskExecutor;
import org.springframework.core.task.support.TaskExecutorAdapter;
import org.springframework.scheduling.annotation.EnableAsync;

import java.util.concurrent.Executors;

@AutoConfiguration
@EnableAsync
@ConditionalOnProperty(prefix = "spring.threads.virtual", name = "enabled", havingValue = "true")
public class VirtualThreadConfig {

    // 2026-12-12: 加 @ConditionalOnMissingBean 防与框架自动配置的同名 Bean 冲突。
    // 本类此前未登记进 AutoConfiguration.imports 而未生效; 本分支补登记后,
    // 开启虚拟线程的服务 (如 auth) 在启动期双注册 applicationTaskExecutor
    // 而 APPLICATION FAILED TO START (E2E 实测)。框架内置的同名 Bean 此时
    // 已是虚拟线程执行器, 故本类退让即可, 语义不变。
    @Bean
    @ConditionalOnMissingBean(name = "applicationTaskExecutor")
    public AsyncTaskExecutor applicationTaskExecutor() {
        return new TaskExecutorAdapter(Executors.newVirtualThreadPerTaskExecutor());
    }
}
