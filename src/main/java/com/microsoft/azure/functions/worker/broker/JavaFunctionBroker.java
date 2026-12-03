package com.microsoft.azure.functions.worker.broker;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.ParameterizedType;
import java.lang.reflect.Type;
import java.net.URL;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;

import com.microsoft.azure.functions.HttpRequestMessage;
import com.microsoft.azure.functions.HttpResponseMessage.IOConsumer;
import com.microsoft.azure.functions.cache.CacheKey;
import com.microsoft.azure.functions.internal.spi.middleware.Middleware;
import com.microsoft.azure.functions.rpc.messages.*;
import com.microsoft.azure.functions.spi.inject.FunctionInstanceInjector;
import com.microsoft.azure.functions.worker.Constants;
import com.microsoft.azure.functions.worker.WorkerLogManager;
import com.microsoft.azure.functions.worker.binding.BindingDataStore;
import com.microsoft.azure.functions.worker.binding.BindingDefinition;
import com.microsoft.azure.functions.worker.binding.ExecutionContextDataSource;
import com.microsoft.azure.functions.worker.binding.ExecutionRetryContext;
import com.microsoft.azure.functions.worker.binding.ExecutionTraceContext;
import com.microsoft.azure.functions.worker.cache.WorkerObjectCache;
import com.microsoft.azure.functions.worker.chain.FunctionExecutionMiddleware;
import com.microsoft.azure.functions.worker.chain.InvocationChainFactory;
import com.microsoft.azure.functions.worker.chain.SdkTypeMiddleware;
import com.microsoft.azure.functions.worker.description.FunctionMethodDescriptor;
import com.microsoft.azure.functions.worker.reflect.ClassLoaderProvider;
import com.microsoft.azure.functions.sdktype.SdkParameterAnalysisResult;
import com.microsoft.azure.functions.sdktype.SdkParameterAnalyzer;
import org.apache.commons.lang3.exception.ExceptionUtils;
import org.apache.commons.lang3.tuple.ImmutablePair;

import static com.microsoft.azure.functions.worker.Constants.JAVA_ENABLE_SDK_TYPES;

/**
 * A broker between JAR methods and the function RPC. It can load methods using
 * reflection, and invoke them at runtime. Thread-Safety: Multiple thread.
 */
public class JavaFunctionBroker {

	//TODO: build dedicate ImmutablePair class with meaningful fields.
	private final Map<String, ImmutablePair<String, FunctionDefinition>> methods;
	private final ClassLoaderProvider classLoaderProvider;
	private String workerDirectory;
	private volatile boolean oneTimeLogicInitialized = false;
	private volatile InvocationChainFactory invocationChainFactory;
	private volatile FunctionInstanceInjector functionInstanceInjector;
	private final Object oneTimeLogicInitializationLock = new Object();
	private List<Middleware> serviceLoadedMiddlewares = new ArrayList<>();
	private final Map<String, InvocationChainFactory> functionFactories = new ConcurrentHashMap<>();
	private final SdkParameterAnalyzer sdkParameterAnalyzer = new SdkParameterAnalyzer();
	private WorkerObjectCache<CacheKey> workerObjectCache = null;
	private ClassLoader userContextClassLoader;
	private volatile Boolean cachedSdkTypesEnabled = null;

	private FunctionInstanceInjector newInstanceInjector() {
		return new FunctionInstanceInjector() {
			@Override
			public <T> T getInstance(Class<T> functionClass) throws Exception {
				return functionClass.newInstance();
			}
		};
	}

	public JavaFunctionBroker(ClassLoaderProvider classLoaderProvider) {
		this.methods = new ConcurrentHashMap<>();
		this.classLoaderProvider = classLoaderProvider;
	}

	public void loadMethod(FunctionMethodDescriptor descriptor, Map<String, BindingInfo> bindings)
			throws ClassNotFoundException, NoSuchMethodException, IOException {
		descriptor.validate();
		addSearchPathsToClassLoader(descriptor);
		initializeOneTimeLogics();
		FunctionDefinition functionDefinition = new FunctionDefinition(descriptor, bindings, classLoaderProvider);

		if (isJavaSdkTypesEnabled()) {
			createInvocationChainFactory(functionDefinition, bindings);
		}

		this.methods.put(descriptor.getId(), new ImmutablePair<>(descriptor.getName(), functionDefinition));
	}

	private void createInvocationChainFactory(FunctionDefinition functionDefinition, Map<String, BindingInfo> bindings) {
		SdkParameterAnalysisResult sdkParameterAnalysisResult =
				this.sdkParameterAnalyzer.analyze(functionDefinition.getCandidate().getMethod());

		List<Middleware> functionMws = new ArrayList<>(this.serviceLoadedMiddlewares);
		boolean hasAnySdkTypes = sdkParameterAnalysisResult.hasAnySdkTypes();

		if (hasAnySdkTypes) {
			functionMws.add(new SdkTypeMiddleware(userContextClassLoader,
					sdkParameterAnalysisResult.getSdkTypeDescriptors(),
					this.sdkParameterAnalyzer.getRegistry()));
		}

		functionMws.add(getFunctionExecutionMiddleWare(userContextClassLoader));

		InvocationChainFactory factory = new InvocationChainFactory(functionMws);
		String functionId = functionDefinition.getDescriptor().getId();
		this.functionFactories.put(functionId, factory);

		WorkerLogManager.getSystemLogger().info("Created custom invocationChainFactory for function "
				+ functionId + ", supportsDeferredBinding=" + hasAnySdkTypes);
	}

	private void initializeOneTimeLogics() {
		if (!oneTimeLogicInitialized) {
			synchronized (oneTimeLogicInitializationLock) {
				if (!oneTimeLogicInitialized) {
					userContextClassLoader = classLoaderProvider.createClassLoader();

					if (isJavaSdkTypesEnabled()) {
						this.workerObjectCache = new WorkerObjectCache<>();
						loadGlobalMiddlewares();
					} else {
						initializeInvocationChainFactory();
					}

					// Initialize the injector before flipping the flag. The outer check on
					// oneTimeLogicInitialized is lock-free, so a concurrent load thread that sees the
					// flag set will skip init and can invoke while functionInstanceInjector is still
					// null. See issue #879.
					initializeFunctionInstanceInjector();
					oneTimeLogicInitialized = true;
				}
			}
		}
	}

	private void loadGlobalMiddlewares() {
		ClassLoader prevContextClassLoader = Thread.currentThread().getContextClassLoader();
		try {
			//ServiceLoader will use thread context classloader to verify loaded class
			Thread.currentThread().setContextClassLoader(userContextClassLoader);
			for (Middleware middleware : ServiceLoader.load(Middleware.class)) {
				this.serviceLoadedMiddlewares.add(middleware);
				WorkerLogManager.getSystemLogger().info("Loading discovered middleware " + middleware.getClass().getSimpleName());
			}
		} finally {
			Thread.currentThread().setContextClassLoader(prevContextClassLoader);
		}
	}

	private void initializeInvocationChainFactory() {
        ClassLoader prevContextClassLoader = Thread.currentThread().getContextClassLoader();
		try {
			//ServiceLoader will use thread context classloader to verify loaded class
			Thread.currentThread().setContextClassLoader(userContextClassLoader);
			for (Middleware middleware : ServiceLoader.load(Middleware.class)) {
				this.serviceLoadedMiddlewares.add(middleware);
				WorkerLogManager.getSystemLogger().info("Load middleware " + middleware.getClass().getSimpleName());
			}
		} finally {
			Thread.currentThread().setContextClassLoader(prevContextClassLoader);
		}

		ArrayList<Middleware> middlewares = new ArrayList<>(this.serviceLoadedMiddlewares);
		middlewares.add(getFunctionExecutionMiddleWare(userContextClassLoader));
		this.invocationChainFactory = new InvocationChainFactory(middlewares);
	}

	private void initializeFunctionInstanceInjector() {
		ClassLoader prevContextClassLoader = Thread.currentThread().getContextClassLoader();
		try {
			//ServiceLoader will use thread context classloader to verify loaded class
			Thread.currentThread().setContextClassLoader(classLoaderProvider.createClassLoader());
			Iterator<FunctionInstanceInjector> iterator = ServiceLoader.load(FunctionInstanceInjector.class).iterator();
			if (iterator.hasNext()) {
				this.functionInstanceInjector = iterator.next();
				WorkerLogManager.getSystemLogger().info("Load function instance injector: " + this.functionInstanceInjector.getClass().getName());
				if (iterator.hasNext()){
					WorkerLogManager.getSystemLogger().warning("Customer function app has multiple FunctionInstanceInjector implementations.");
					throw new RuntimeException("Customer function app has multiple FunctionInstanceInjector implementations");
				}
			}else {
				this.functionInstanceInjector = newInstanceInjector();
				WorkerLogManager.getSystemLogger().info("Didn't find any function instance injector, creating function class instance every invocation.");
			}
		} finally {
			Thread.currentThread().setContextClassLoader(prevContextClassLoader);
		}
	}

	private FunctionExecutionMiddleware getFunctionExecutionMiddleWare(ClassLoader classLoader) {
		FunctionExecutionMiddleware functionExecutionMiddleware = new FunctionExecutionMiddleware(
				JavaMethodExecutors.createJavaMethodExecutor(classLoader));
		WorkerLogManager.getSystemLogger().info("Load last middleware: FunctionExecutionMiddleware");
		return functionExecutionMiddleware;
	}

	public Optional<TypedData> invokeMethod(String id, InvocationRequest request, List<ParameterBinding> outputs)
			throws Exception {
		BindingDataStore dataStore = invoke(id, request, null);
		Object rawBody = dataStore.getHttpResponseRawBody();
		if (rawBody instanceof InputStream) {
			try (InputStream ignored = (InputStream) rawBody) {
				throw new UnsupportedOperationException("Streaming HTTP responses require the HTTP proxy to be enabled.");
			}
		}
		if (rawBody instanceof IOConsumer) {
			throw new UnsupportedOperationException("Streaming HTTP responses require the HTTP proxy to be enabled.");
		}
		outputs.addAll(dataStore.getOutputParameterBindings(true));
		return dataStore.getDataTargetTypedValue(BindingDataStore.RETURN_NAME);
	}

	/**
	 * Result returned by {@link #invokeMethodForHttpProxy(String, InvocationRequest, InputStream, List)}.
	 * Exposes both the protobuf return value (for the gRPC reply) and the raw
	 * (unserialized) HTTP response body so the HTTP proxy path can stream
	 * {@code InputStream} / {@code HttpResponseMessage.IOConsumer} bodies directly
	 * to the {@code HttpExchange} response stream without first buffering them
	 * through a protobuf {@code TypedData}.
	 */
	public static final class HttpInvocationOutcome {
		private final Optional<TypedData> returnValue;
		private final Object rawHttpResponseBody;

		public HttpInvocationOutcome(Optional<TypedData> returnValue, Object rawHttpResponseBody) {
			this.returnValue = returnValue;
			this.rawHttpResponseBody = rawHttpResponseBody;
		}

		public Optional<TypedData> getReturnValue() {
			return returnValue;
		}

		/**
		 * The raw response body object set by the user function (e.g. the
		 * {@code InputStream} or {@code IOConsumer} passed to
		 * {@code HttpResponseMessage.Builder.bodyStream(...)}), or {@code null}
		 * if no HTTP response was produced or the body was already serialized.
		 */
		public Object getRawHttpResponseBody() {
			return rawHttpResponseBody;
		}
	}

	/**
	 * Variant of {@link #invokeMethod(String, InvocationRequest, List)} for the
	 * HTTP proxy dispatch path that, in addition to the protobuf reply, exposes
	 * the unserialized HTTP response body so streaming bodies can be written
	 * directly to the HTTP response.
	 *
	 * @param streamingRequestBody live request body for
	 *                             {@code HttpRequestMessage<InputStream>} parameters,
	 *                             or {@code null} when the body is already buffered
	 *                             in {@code request}
	 */
	public HttpInvocationOutcome invokeMethodForHttpProxy(String id, InvocationRequest request,
			InputStream streamingRequestBody, List<ParameterBinding> outputs) throws Exception {
		BindingDataStore dataStore = invoke(id, request, streamingRequestBody);
		Object rawHttpResponseBody = dataStore.getHttpResponseRawBody();
		try {
			outputs.addAll(dataStore.getOutputParameterBindings(true));
			Optional<TypedData> returnValue = dataStore.getDataTargetTypedValue(BindingDataStore.RETURN_NAME);
			return new HttpInvocationOutcome(returnValue, rawHttpResponseBody);
		} catch (Exception | Error ex) {
			closeHttpResponseBody(rawHttpResponseBody, ex);
			throw ex;
		}
	}

	private static void closeHttpResponseBody(Object body, Throwable failure) {
		if (body instanceof InputStream) {
			try {
				((InputStream) body).close();
			} catch (IOException closeFailure) {
				failure.addSuppressed(closeFailure);
			}
		}
	}

	private BindingDataStore invoke(String id, InvocationRequest request, InputStream streamingRequestBody)
			throws Exception {
		ExecutionContextDataSource executionContextDataSource = buildExecutionContext(id, request, streamingRequestBody);

		try {
			if (isJavaSdkTypesEnabled()) {
				this.functionFactories.get(id).create().doNext(executionContextDataSource);
			} else {
				this.invocationChainFactory.create().doNext(executionContextDataSource);
			}
			return executionContextDataSource.getDataStore();
		} catch (Exception | Error ex) {
			closeHttpResponseBody(executionContextDataSource.getDataStore().getHttpResponseRawBody(), ex);
			throw ex;
		}
	}

	private ExecutionContextDataSource buildExecutionContext(String id, InvocationRequest request,
			InputStream streamingRequestBody) throws NoSuchMethodException {
		ImmutablePair<String, FunctionDefinition> methodEntry = this.methods.get(id);
		FunctionDefinition functionDefinition = methodEntry.right;
		if (functionDefinition == null) {
			throw new NoSuchMethodException("Cannot find method with ID \"" + id + "\"");
		}
		BindingDataStore dataStore = new BindingDataStore();
		dataStore.setBindingDefinitions(functionDefinition.getBindingDefinitions());
		dataStore.addTriggerMetadataSource(getTriggerMetadataMap(request));
		dataStore.addParameterSources(request.getInputDataList(), streamingRequestBody);
		ExecutionTraceContext traceContext = new ExecutionTraceContext(request.getTraceContext().getTraceParent(),
				request.getTraceContext().getTraceState(), request.getTraceContext().getAttributesMap());
		ExecutionRetryContext retryContext = new ExecutionRetryContext(request.getRetryContext().getRetryCount(),
				request.getRetryContext().getMaxRetryCount(), request.getRetryContext().getException());
		ExecutionContextDataSource executionContextDataSource = new ExecutionContextDataSource(
				request.getInvocationId(),
				traceContext,
				retryContext,
				methodEntry.left,
				dataStore,
				functionDefinition.getCandidate(),
				functionDefinition.getContainingClass(),
				request.getInputDataList(),
				this.functionInstanceInjector,
				this.workerObjectCache);
		dataStore.addExecutionContextSource(executionContextDataSource);
		return executionContextDataSource;
	}

	public Optional<String> getMethodName(String id) {
		return Optional.ofNullable(this.methods.get(id)).map(entry -> entry.left);
	}

	public boolean isHttpTrigger(String id) {
		ImmutablePair<String, FunctionDefinition> entry = this.methods.get(id);
		return entry != null && entry.right.getBindingDefinitions().values().stream()
			.anyMatch(BindingDefinition::isHttpTrigger);
	}

	public boolean isHttpOutput(String id, String name) {
		ImmutablePair<String, FunctionDefinition> entry = this.methods.get(id);
		if (entry == null) {
			return false;
		}
		BindingDefinition definition = entry.right.getBindingDefinitions().get(name);
		return definition != null && definition.isHttpOutput();
	}

	/**
	 * Returns true when the function with the given id declares an
	 * {@link HttpRequestMessage} parameter whose body type argument is
	 * exactly {@link InputStream}. The HTTP proxy dispatch path uses
	 * this to decide whether to skip the buffered body read and instead expose
	 * the live HTTP request body as an {@code InputStream}.
	 */
	public boolean methodHasStreamingHttpBody(String id) {
		ImmutablePair<String, FunctionDefinition> entry = this.methods.get(id);
		if (entry == null) {
			return false;
		}
		MethodBindInfo mbi = entry.right.getCandidate();
		for (ParamBindInfo p : mbi.getParams()) {
			Type t = p.getType();
			if (!(t instanceof ParameterizedType)) {
				continue;
			}
			ParameterizedType pt = (ParameterizedType) t;
			if (pt.getRawType() != HttpRequestMessage.class) {
				continue;
			}
			Type[] args = pt.getActualTypeArguments();
			if (args.length == 0) {
				continue;
			}
			if (args[0] == InputStream.class) {
				return true;
			}
		}
		return false;
	}

	// TODO the scope should be package private for testability. Modify the package name as same as main package
	public Map<String, TypedData> getTriggerMetadataMap(InvocationRequest request) {
		String    name ="";
		TypedData dataWithHttp = null;
		for(ParameterBinding e: request.getInputDataList()) {
			if (e.getData().hasHttp()) {
				dataWithHttp = e.getData();
				name = e.getName();
				break;
			}
		}

		Map<String, TypedData> triggerMetadata = new HashMap(request.getTriggerMetadataMap());
		if (!name.isEmpty() && !triggerMetadata.containsKey(name)) {
			triggerMetadata.put(name, dataWithHttp);
		}
		String requestKey = Constants.TRIGGER_METADATA_DOLLAR_REQUEST_KEY;
		if (dataWithHttp != null & !triggerMetadata.containsKey(requestKey)) {
			triggerMetadata.put(requestKey, dataWithHttp);
		}
		return Collections.unmodifiableMap(triggerMetadata);
	}

	private void addSearchPathsToClassLoader(FunctionMethodDescriptor function) throws IOException {
		URL jarUrl = new File(function.getJarPath()).toURI().toURL();
		classLoaderProvider.addCustomerUrl(jarUrl);
		if(function.getLibDirectory().isPresent()) {
			registerWithClassLoaderProvider(function.getLibDirectory().get());
		}else{
			registerJavaLibrary(function.isWarmup());
		}
	}

	void registerWithClassLoaderProvider(File libDirectory) {
		try {
			addDirectory(libDirectory);
		} catch (Exception ex) {
			ExceptionUtils.rethrow(ex);
		}
	}

	void registerJavaLibrary(boolean isWarmup){
		try {
			if (!isTesting() && !isWarmup){
				addJavaAnnotationLibrary();
			}
		} catch (Exception ex) {
			ExceptionUtils.rethrow(ex);
		}
	}

	void addDirectory(File directory) throws IOException {
		if (!directory.exists()) {
			return;
		}
		File[] jarFiles = directory.listFiles(file -> file.isFile() && file.getName().endsWith(".jar"));
		for (File file : jarFiles){
			classLoaderProvider.addCustomerUrl(file.toURI().toURL());
		}
		addJavaAnnotationLibrary();
	}

	public void addJavaAnnotationLibrary() throws IOException {
		String javaLibPath = workerDirectory + Constants.JAVA_LIBRARY_DIRECTORY;
		File javaLib = new File(javaLibPath);
		if (!javaLib.exists()) throw new FileNotFoundException("Error loading java annotation library jar, location doesn't exist: " + javaLibPath);
		File[] files = javaLib.listFiles(file -> file.getName().contains(Constants.JAVA_LIBRARY_ARTIFACT_ID) && file.getName().endsWith(".jar"));
		if (files.length == 0) throw new FileNotFoundException("Error loading java annotation library jar, no jar find from path:  " + javaLibPath);
		if (files.length > 1) throw new FileNotFoundException("Error loading java annotation library jar, multiple jars find from path:  " + javaLibPath);
		classLoaderProvider.addWorkerUrl(files[0].toURI().toURL());
	}

	private boolean isTesting(){
		if(System.getProperty("azure.functions.worker.java.skip.testing") != null
				&& System.getProperty("azure.functions.worker.java.skip.testing").equals("true")) {
			return true;
		} else {
			return false;
		}
	}

	public void setWorkerDirectory(String workerDirectory) {
		this.workerDirectory = workerDirectory;
	}

	private boolean isJavaSdkTypesEnabled() {
		if (cachedSdkTypesEnabled == null) {
			synchronized (this) {
				if (cachedSdkTypesEnabled == null) {
					String value = System.getenv(JAVA_ENABLE_SDK_TYPES);
					// default to true unless explicitly set to "false"
					cachedSdkTypesEnabled = !"false".equalsIgnoreCase(value);
					WorkerLogManager.getSystemLogger().info(
						"Initialized SDK types enabled flag: " + cachedSdkTypesEnabled + 
						" (from '" + JAVA_ENABLE_SDK_TYPES + "' environment variable : " + (value != null ? "'" + value + "'" : "null") + ")"
					);
				}
			}
		}

		return cachedSdkTypesEnabled;
	}
}
