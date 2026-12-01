// Copyright (c) .NET Foundation. All rights reserved.
// Licensed under the MIT License. See License.txt in the project root for license information.

using Newtonsoft.Json.Linq;
using System;
using System.Threading.Tasks;
using Xunit;

namespace Azure.Functions.Java.Tests.E2E
{
    [Collection(Constants.FunctionAppCollectionName)]
    public class EventGridEndToEndTests
    {
        [Fact]
        public async Task EventGridTrigger_WritesEventToQueue()
        {
            string eventId = Guid.NewGuid().ToString();
            var content = new JObject
            {
                ["id"] = eventId,
                ["eventType"] = "Test.LocalEvent",
                ["subject"] = "emulatedtests",
                ["eventTime"] = DateTime.UtcNow.ToString("o"),
                ["data"] = new JObject { ["message"] = "Hello, World" },
                ["dataVersion"] = "1.0"
            };

            await StorageHelpers.CreateQueue(Constants.EventGridTriggerOutputQueueName);
            await StorageHelpers.ClearQueue(Constants.EventGridTriggerOutputQueueName);
            try
            {
                Assert.True(await Utilities.InvokeEventGridTrigger("EventGridTriggerJava", content));
                string message = await StorageHelpers.ReadFromQueue(Constants.EventGridTriggerOutputQueueName);
                Assert.Equal(eventId, JObject.Parse(message)["id"].ToString());
            }
            finally
            {
                await StorageHelpers.ClearQueue(Constants.EventGridTriggerOutputQueueName);
            }
        }
    }
}
