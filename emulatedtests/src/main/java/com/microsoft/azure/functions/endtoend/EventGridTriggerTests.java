package com.microsoft.azure.functions.endtoend;

import com.microsoft.azure.functions.ExecutionContext;
import com.microsoft.azure.functions.OutputBinding;
import com.microsoft.azure.functions.annotation.EventGridTrigger;
import com.microsoft.azure.functions.annotation.FunctionName;
import com.microsoft.azure.functions.annotation.QueueOutput;

public final class EventGridTriggerTests {
    @FunctionName("EventGridTriggerJava")
    public void eventGridHandler(
            @EventGridTrigger(name = "eventgrid") final String eventContent,
            @QueueOutput(name = "output", queueName = "test-eventgrid-trigger-java", connection = "AzureWebJobsStorage") final OutputBinding<String> output,
            final ExecutionContext context) {
        context.getLogger().info("Java Event Grid trigger function executed.");
        output.setValue(eventContent);
    }
}
