package com.microsoft.azure.functions.endtoend.springcloud;

import com.microsoft.azure.functions.ExecutionContext;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.annotation.Bean;
import org.springframework.messaging.Message;

import java.util.function.Function;

@SpringBootApplication
public class Config {

    public static void main(final String[] args) {
        SpringApplication.run(Config.class, args);
    }

    @Bean
    public Function<String, String> echo() {
        return payload -> payload;
    }

    @Bean
    public Function<Message<String>, String> uppercase() {
        return message -> {
            final String value = message.getPayload();
            final ExecutionContext context = (ExecutionContext) message.getHeaders().get("executionContext");
            if(context != null)
                context.getLogger().info(new StringBuilder().append("Function: ")
                        .append(context.getFunctionName()).append(" is uppercasing ").append(value.toString()).toString());
            return value.toUpperCase();
        };
    }
}

