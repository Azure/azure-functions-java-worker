// Copyright (c) .NET Foundation. All rights reserved.
// Licensed under the MIT License. See License.txt in the project root for license information.

using Newtonsoft.Json.Linq;
using System.Net;
using System.Threading.Tasks;
using Xunit;

namespace Azure.Functions.Java.Tests.E2E
{
    [Collection(Constants.FunctionAppCollectionName)]
    public class DurableEndToEndTests
    {
        private readonly FunctionAppFixture _fixture;

        public DurableEndToEndTests(FunctionAppFixture fixture)
        {
            _fixture = fixture;
        }

        [Fact]
        public async Task Durable_OrchestrationCompletes()
        {
            JObject result = await Utilities.StartOrchestration("StartOrchestration", HttpStatusCode.Created);
            Assert.NotNull(result);

            string statusUrl = result["statusQueryGetUri"].ToString();
            await Utilities.RetryAsync(async () =>
            {
                result = await Utilities.InvokeUri(statusUrl);
                string runtimeStatus = result["runtimeStatus"].ToString();
                Assert.NotEqual("Failed", runtimeStatus);
                Assert.NotEqual("Terminated", runtimeStatus);
                return runtimeStatus == "Completed";
            });
        }
    }
}
