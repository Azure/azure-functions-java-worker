# Emulated Java worker tests

This suite runs a Java function app locally with Azure Functions Core Tools and
[Azurite](https://github.com/Azure/Azurite). It requires no Azure subscription,
cloud resources, service credentials or public HTTP test endpoint.

## Coverage

- Storage queue and blob triggers and bindings, including blob SDK types.
- HTTP responses, errors, binding metadata, custom status codes, class loading,
  shared static state, Java version and font support.
- Spring Cloud Function HTTP handlers.
- Durable orchestration and activities backed by Azurite.
- Event Grid trigger delivery simulated by a local webhook request. An Azurite
  queue verifies that the Java handler received the event, not just that the
  webhook accepted it.

The former cloud service suites for Cosmos DB, Event Hubs, Service Bus, SQL,
Confluent Kafka, Event Grid publishing and Application Insights are not included.
Adding other service emulators is outside this suite's current scope.

## Prerequisites

- JDK 8 or later and Maven 3.2 or later.
- .NET 6 SDK and runtime for the test project.
- Node.js, Azurite and Azure Functions Core Tools v4.
- The worker built from this checkout and installed into the repository-local
  `Azure.Functions.Cli` directory. CI uses `package-pipeline.ps1 -skipNuget`
  followed by `setup-tests-pipeline.ps1` to prepare this layout.

Package and extension bundle downloads still require network access. See the
repository [README](../README.md#package-feed) for package feed configuration.

## Running

From the repository root, package the Java app:

```powershell
mvn -s settings.xml -f emulatedtests\pom.xml clean package
```

In a separate terminal, start Azurite:

```powershell
azurite --skipApiVersionCheck --location .azurite
```

Then run the tests from the repository root:

```powershell
$env:AzureWebJobsStorage = "UseDevelopmentStorage=true"
dotnet test emulatedtests\Azure.Functions.Java.Tests.E2E\Azure.Functions.Java.Tests.E2E\Azure.Functions.Java.Tests.E2E.csproj
```

The fixture starts the repository-local Core Tools host on `localhost:7071` and
stops it after the tests. Use an isolated environment with that port available.
To reuse a host you started on another local port, set `FunctionAppUrl` to its
loopback URL, such as `http://127.0.0.1:7075`. Set `AzureWebJobsStorage` to the same
Azurite connection string used by that host.

Keep the extension bundle in `host.json`. Durable, Event Grid and storage
bindings require the corresponding host extensions.

## CI

The public, official and integration-test pipelines all use the shared
`run-emulated-tests-windows.yml` and `run-emulated-tests-linux.yml` job templates.
These jobs start Azurite and supply `UseDevelopmentStorage=true`; they do not
provision or connect to Azure service resources.