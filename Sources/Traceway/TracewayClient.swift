import Foundation
import OpenTelemetryApi
import OpenTelemetrySdk

/// Replaces the parts of the SDK that touch the platform or the network, so
/// tests can run it against in-memory exporters and a fake server.
struct TracewayTestOverrides {
    var logExporter: LogRecordExporter?
    var spanExporter: SpanExporter?
    var transport: HTTPTransport?
    /// Nil keeps state in memory only.
    var stateDirectory: URL?
    var deviceAttributes: [String: String] = [:]
    var random: (() -> Double)?
    var opampMinPollIntervalMs: Int64?
    /// Stands in for the wireframe recorder.
    var replaySource: ReplaySource?
    /// Receives each metrics payload instead of the network and answers with
    /// an HTTP status. Without it, a test that keeps OTLP logs in memory
    /// (`logExporter`) has its metrics discarded, and one that does not
    /// sends them through `transport`.
    var metricsSink: ((Data) -> Int)?
    var metricsScheduler: MetricsScheduler?
    /// Starts the vitals (and the hang watchdog) with this host; on the
    /// `metricsScheduler`'s clock when there is one.
    var vitalsHost: VitalsHost?
    /// Stands in for taking the main thread's stack during a hang.
    var captureMainStack: (() -> [UInt]?)?
    /// Reads log lines from here instead of the unified log.
    var osLogSource: OSLogEntrySource?
    /// How long a likely out-of-memory exit waits for MetricKit.
    var exitReasonGraceMs: Int64?
    /// `start` returns once the client's queue has started the client, so a
    /// test can read its state at once. False: it returns as an app's
    /// `initialize` does, while the client still starts.
    var waitsForStart = true
    /// The monotonic clock (milliseconds) of the uploads' backoffs.
    var uptimeMs: (() -> Int64)?
}

private let maxErrorsPerMinute = 60
private let duplicateErrorWindowMs: Int64 = 1000
private let maxGlobalAttributes = 64
/// A rule may answer the event of another rule's `emit` action this many
/// deep; a rule that emits what it matches would otherwise never return.
private let maxEmitDepth = 4
/// The first health report waits this long; each next one twice as long, up
/// to `maxHealthDelayMs`, as the browser SDK does.
private let healthDelayMs = 1000
private let maxHealthDelayMs = 300_000

/// The Traceway SDK. Start it with `Traceway.initialize`; `TracewayClient.shared`
/// is the running instance.
///
/// Every record is an OpenTelemetry log record or span made with the
/// official opentelemetry-swift SDK. The client routes each one by its
/// signal's mode (stream, buffer, off) from the effective settings — the
/// built-in defaults, the app's `collection`, the server's rules over OpAMP,
/// clamped to the ceilings the options set — and runs triggers and captures
/// on every record. All state lives on one serial queue, so it is safe to
/// use from any thread or task.
public final class TracewayClient: @unchecked Sendable {
    private static let queueKey = DispatchSpecificKey<UInt8>()
    private static let sharedLock = NSLock()
    private static var _shared: TracewayClient?
    /// Held for a whole start: two `initialize` calls at once share one
    /// client instead of each starting one on the same files.
    private static let startLock = NSLock()

    private static var _everStarted = false

    /// The running client: nil before `Traceway.initialize`, and from the
    /// moment `shutdown` is called (it may still be sending what it
    /// recorded; nothing more is recorded through it).
    public static var shared: TracewayClient? {
        guard let client = installed, !client.isStopping else { return nil }
        return client
    }

    /// The client last started, also while it shuts down.
    private static var installed: TracewayClient? {
        sharedLock.lock(); defer { sharedLock.unlock() }
        return _shared
    }

    /// Whether a client was started in this process. A call after a
    /// `shutdown` was the app's choice; one before any start is a mistake
    /// worth one line.
    static var everStarted: Bool {
        sharedLock.lock(); defer { sharedLock.unlock() }
        return _everStarted
    }

    private static func markStarted() {
        sharedLock.lock()
        _everStarted = true
        sharedLock.unlock()
    }

    let queue = DispatchQueue(label: "app.traceway.client", qos: .utility)
    let options: TracewayOptions
    private let overrides: TracewayTestOverrides?
    /// Without a connection string the SDK runs standalone: no OpAMP, no
    /// replay uploads, no session records, and every record goes to the
    /// `telemetry` receivers.
    let standalone: Bool
    private let token: String?
    let endpoints: TracewayEndpoints?
    let routes: TelemetryRoutes
    let control: ControlState
    let buffer: RingBuffer<TelemetryItem>
    let triggers: TriggerEngine
    let transport: HTTPTransport
    let recordings: RecordingsTransport
    let replay: ReplayController
    /// App performance metrics: the aggregates and their uploads.
    let metrics: MetricsRecorder
    let memoryPeaks: MemoryPeaks
    /// Start, display, frame and hang measurements; nil without
    /// `captureMetrics` and `captureAppHangs` (with only the latter, only
    /// its hang watchdog runs). The UIKit hooks give it its host.
    let vitals: AppVitals?
    /// `AppHang` issues from the vitals' watchdog; nil without
    /// `captureAppHangs`.
    let appHangs: AppHangMonitor?
    /// Where `appHangs` reports, set once the client is initialized.
    private let hangSink = Locked<((AppHangReport) -> Void)?>(nil)
    /// Reads the app's unified-log entries (`log.source: oslog`); used on
    /// `logQueue` only.
    private var osLog: OSLogReader?
    private let logQueue = DispatchQueue(label: "app.traceway.logs", qos: .utility)
    private var logTimer: DispatchWorkItem?
    private let readsOSLog = Locked(false)
    /// The work of `afterLogs` calls waiting for the log read queued or
    /// running now, if any.
    private let waitingForLogs = Locked(LogWaiters())
    /// Whether console lines are recorded now (`captureLogs` and the
    /// console's mode), read off the client's queue.
    private let consoleCaptured = Locked(false)
    /// When the console signal last came back on, until the unified log's
    /// reader has skipped what was logged while it was off.
    private let consoleResumedAt = Locked<Date?>(nil)
    /// This run, as the next run will read it; and the last run.
    private var runRecord: RunRecord?
    private var previousRun: RunRecord?
    /// When this run's client was made (Unix ms): what the buffer holds from
    /// before is an earlier run's.
    private let startedAtMs = Clock.nowMs()
    /// The `app.oom` count of a likely out-of-memory exit, waiting for
    /// MetricKit to say it was a crash.
    private var pendingOOM: DispatchWorkItem?
    /// What the metrics pipeline reads from any thread: the session, the
    /// installation id, the resource and the state store, as the client's
    /// queue last set them.
    private let metricsSession = Locked<String?>(nil)
    private let metricsInstallation = Locked("")
    private let metricsResource = Locked<[String: String]>([:])
    private let metricsStore = Locked(StateStore(directory: nil))

    private var globalAttributes: [String: String] = [:]
    private(set) var resourceAttributes: [String: String] = [:]
    private(set) var store = StateStore(directory: nil) {
        didSet { metricsStore.value = store }
    }
    private var outbox: Outbox?
    /// Traceway's queue when the live one belongs to another receiver.
    private var tracewayOutbox: Outbox?
    private var persisted: BufferPersistence?
    private(set) var sessions: SessionManager?
    private(set) var router: TelemetryRouter?
    private var logSink: BatchLogRecordProcessor?
    private var spanSink: SpanBatcher?
    /// Set once while the client starts.
    private(set) var loggerProvider: LoggerProviderSdk?
    private var logger: OpenTelemetryApi.Logger?
    /// Made with the client and never changed (any thread): a request or
    /// an interaction started right after `initialize`, while the client's
    /// queue still starts it, gets a real span without waiting.
    private(set) var tracerProvider: TracerProviderSdk?
    private(set) var tracer: Tracer?
    /// The client's resource once it has started. A span begun before that
    /// was made under what was known then, and is given this one when it
    /// is routed.
    private var startedResource: Resource?
    private var opamp: OpampClient?
    private(set) var instanceUid: [UInt8] = Array(repeating: 0, count: 16)
    private(set) var screenRecorder: ReplaySource?
    private var stateDirectory: URL?

    private var started = false
    /// Whether the client's queue is done starting the client
    /// (`startOnQueue`); `initialize` returns before it is.
    private let startFinished = Locked(false)
    /// The session and the installation as the client's queue last set
    /// them: the getters read these, not the queue.
    private let currentSession = Locked<String?>(nil)
    private let currentInstance = Locked(Ids.uuidString(Array(repeating: 0, count: 16)))
    private let shutdownLock = NSLock()
    private var shutdownState = false
    /// From the moment `shutdown` is called: a start then makes a new client.
    private var stoppingState = false
    /// Left when the shutdown is over; later `shutdown` calls wait on it.
    private let stopped = DispatchGroup()
    /// Read from the main thread too (taps, navigation), so it is locked.
    private(set) var isShutdown: Bool {
        get {
            shutdownLock.lock(); defer { shutdownLock.unlock() }
            return shutdownState
        }
        set {
            shutdownLock.lock()
            shutdownState = newValue
            shutdownLock.unlock()
        }
    }
    var isStopping: Bool {
        shutdownLock.lock(); defer { shutdownLock.unlock() }
        return stoppingState
    }

    /// A shutdown can start as soon as the client becomes shared. Serialize
    /// registration with that transition so it cannot leave a late hook behind.
    ///
    /// The handlers are installed on the calling thread, before the client's
    /// queue has read the installation and the session: a crash is recorded
    /// from the first moment, with what describes the app. The rest of the
    /// record's metadata follows once the client has started.
    func installProcessCapture() {
        shutdownLock.lock()
        let stopping = stoppingState || shutdownState
        if !stopping {
            CrashReporter.install(owner: ObjectIdentifier(self), baseDir: diagnosticDirectory,
                                  persistToDisk: options.persistToDisk, metadata: baseResource(),
                                  appVersion: serviceVersion)
            StdoutCapture.install(for: self)
        }
        shutdownLock.unlock()
        if !stopping { onQueue { self.updateCrashMetadata() } }
    }

    private var emitDepth = 0
    private var errorTimes: [Int64] = []
    private var lastErrorKey: String?
    private var lastErrorMs: Int64 = 0
    private var suppressedErrors = 0
    /// Errors suppressed in this run, reported on session and health events.
    private var suppressedErrorsTotal = 0
    private var healthTimer: DispatchWorkItem?
    private var nextHealthDelayMs = healthDelayMs
    private var healthReported = false
    /// The images policy in effect when the current session started.
    private var sessionImages: (id: String, policy: TracewayImagePolicy)?
    /// Sessions whose start (or resumption) was reported in this run: their
    /// end is reported too, and only theirs.
    private var reportedSessions: Set<String> = []
    /// What the last event of the current session carried: a flush that
    /// changed none of it sends no update.
    private var lastSessionEvent: (id: String, attributes: [String: AttributeValue], globals: [String: String])?
    /// Captures known only from the cached config keep streaming, but start
    /// nothing new until the server has answered.
    private var capturesConfirmed = false
    private var overrideTimer: DispatchWorkItem?
    private var refreshTimer: DispatchWorkItem?
    /// When the last polls a change asked for were made (monotonic ms).
    private var refreshTimes: [Int64] = []
    private var flushTimer: DispatchWorkItem?
    private var progressTimer: DispatchWorkItem?
    private var savedProgressVersion = -1
    private var savedProgress = ""
    private var lastProgressSaveMs: Int64 = 0
    /// Clips flushed so far; an exception compares it before and after its
    /// triggers run.
    private var replayFlushes = 0
    /// Where the app is, for the records that name the screen.
    let screen = ScreenState()
    /// The path of the screen on top, as the last navigation reported it.
    var currentScreen: String? { screen.name }
    /// Event types (`click`, `navigation`, ...) the triggers name.
    private var sequenceKinds: Set<String> = []
    private var screenObservedForSequences = false

    /// What the main thread needs to know to record taps without touching
    /// the client's queue.
    let interaction = InteractionState()

    // MARK: - Starting

    /// `token` is the project token (trimmed; a blank one counts as none);
    /// `baseUrl` the Traceway server, Traceway Cloud when nil or blank.
    /// Without a token the SDK runs standalone and needs `options.telemetry`.
    init(token: String?, baseUrl: String?, options: TracewayOptions, overrides: TracewayTestOverrides? = nil) throws {
        self.options = options
        self.overrides = overrides
        let given = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = given.flatMap { $0.isEmpty ? nil : $0 }
        standalone = token == nil
        if let token = token {
            self.token = token
            let server = baseUrl.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            endpoints = try resolveEndpoints(server ?? Traceway.defaultBaseUrl)
        } else {
            guard options.telemetry?.coversAllSignals == true else {
                throw ConfigurationError(description: given == nil
                    ? "there is no token. Pass the project token from the Connection page, "
                        + "Traceway.initialize(token: \"YOUR_TOKEN\"), or TracewayOptions.telemetry with a url "
                        + "(or all three signal endpoints) to run without Traceway"
                    : "the token is empty. Pass the project token from the Connection page: "
                        + "Traceway.initialize(token: \"YOUR_TOKEN\"). With Traceway.xcconfig, check that "
                        + "TRACEWAY_TOKEN is set and Info.plist has TracewayToken = $(TRACEWAY_TOKEN).")
            }
            self.token = nil
            endpoints = nil
        }
        routes = try TelemetryRoutes.resolve(endpoints: endpoints, token: token, telemetry: options.telemetry)
        for (key, value) in options.attributes where globalAttributes.count < maxGlobalAttributes {
            globalAttributes[key] = value
        }

        var defaults = defaultSettings(
            baselineSampleRate: options.baselineSampleRate,
            recordAllSessions: options.recordAllSessions
        )
        let errorRate = options.sampleRate.isFinite ? min(max(options.sampleRate, 0), 1) : 1
        defaults.signals["errors"]?.sampleRate = errorRate
        defaults.signals["messages"]?.sampleRate = errorRate
        if let collection = options.collection {
            do {
                guard let data = foundationJSONData(collection) else {
                    throw SettingsError(message: "it holds values that are not JSON")
                }
                defaults = applyOverlay(defaults, try parseSettingsDocument(data))
            } catch {
                NSLog("[Traceway] ignoring TracewayOptions.collection: %@", "\(error)")
            }
        }
        let screenCapture = options.screenCapture && !standalone
        if options.screenCapture, standalone, options.debug {
            Log.debug("screenCapture is off without a token (standalone)")
        }
        control = ControlState(
            defaults: defaults,
            ceilings: ceilingsFrom(
                screenCapture: screenCapture,
                captureLogs: options.captureLogs,
                captureNetwork: options.captureNetwork,
                captureNavigation: options.captureNavigation,
                captureUserActions: options.captureUserActions,
                // Standalone, nothing receives the session rows; the session
                // id still correlates records and samples.
                sessions: options.sessions && !standalone,
                captureMetrics: options.captureMetrics,
                replayImages: options.replayImages
            )
        )
        let settings = control.settings
        buffer = RingBuffer(
            maxBytes: settings.bufferMaxBytes,
            maxAgeMs: Int64(settings.bufferMaxAgeSeconds * 1000)
        )
        triggers = TriggerEngine(random: overrides?.random ?? { Double.random(in: 0..<1) })
        triggers.setTriggers(settings.triggers)
        let network = overrides?.transport ?? URLSessionTransport.shared
        transport = endpoints.map { ServerAnswerWatch(inner: network, base: $0.base) } ?? network
        recordings = RecordingsTransport(url: endpoints?.recordings, token: token ?? "", transport: transport,
                                         now: overrides?.uptimeMs ?? Outbox.monotonicMs)
        // A streamed segment should leave before the frame ring wraps, but
        // a small ring (`maxBufferFrames` is the error clip's buffer) must
        // not make a streamed session an upload every fraction of a second,
        // each with a full snapshot: a segment is 5 to 10 seconds.
        let fps = options.effectiveFps
        let ringMs = min(max(1, options.maxBufferFrames), TracewayOptions.maxBufferFramesLimit) * 1000 / fps
        var sessionsRef: (() -> SessionManager?)?
        replay = ReplayController(
            transport: recordings,
            queue: queue,
            sessionId: { sessionsRef?()?.currentId },
            nextSegmentIndex: { sessionsRef?()?.nextSegmentIndex() ?? 0 },
            segmentMs: min(max(ringMs * 4 / 5, TracewayClient.minSegmentMs), 10_000)
        )

        let scheduler = overrides?.metricsScheduler ?? DispatchMetricsScheduler()
        let send: (Data) -> Int
        if let sink = overrides?.metricsSink {
            send = sink
        } else if overrides?.logExporter != nil {
            send = { _ in 200 }
        } else {
            let destination = routes.metrics
            let transport = self.transport
            send = { TracewayClient.postMetrics($0, to: destination, transport: transport) }
        }
        let session = metricsSession, installation = metricsInstallation
        let resource = metricsResource, store = metricsStore
        metrics = MetricsRecorder(
            settings: settings.activeMetrics,
            sessionId: { session.value },
            installationId: { installation.value },
            resource: { resource.value },
            send: send,
            store: { store.value },
            scheduler: scheduler,
            dimensions: options.metricDimensions,
            deferUntilStart: true,
            storageScope: routes.metrics.key,
            endpoint: RefusalGate.name(routes.metrics.url)
        )
        memoryPeaks = MemoryPeaks(recorder: metrics, store: { store.value }, storageScope: routes.metrics.key)
        let screen = self.screen
        if options.captureAppHangs {
            let sink = hangSink
            let capture = overrides?.captureMainStack ?? TracewayClient.mainThreadStack
            appHangs = AppHangMonitor(
                thresholdMs: options.effectiveAppHangThresholdMs,
                captureStack: capture,
                render: { CrashRecordStore.wireTraceBody(arch: BinaryImages.currentArch(),
                                                         images: BinaryImages.capture(), addresses: $0,
                                                         refreshOnMiss: true) },
                context: { TracewayClient.hangContext(screen: screen, session: session.value,
                                                      resource: resource.value) },
                report: { hang in sink.value?(hang) }
            )
        } else {
            appHangs = nil
        }
        if options.captureMetrics || appHangs != nil {
            // A test that drives the watchdog with a host of its own drives
            // its clock too.
            let clock: () -> Int64
            if overrides?.vitalsHost != nil, let manual = overrides?.metricsScheduler {
                clock = { manual.now() }
            } else {
                clock = AppVitals.monotonicMs
            }
            let hangThreshold = options.effectiveAppHangThresholdMs
            vitals = AppVitals(
                recorder: metrics,
                currentScreen: { TracewayClient.metricsScreen(screen) },
                scheduler: scheduler,
                uptimeMs: clock,
                watchdogIntervalMs: appHangs != nil ? min(500, hangThreshold / 2) : 500,
                reportHangsWithDebugger: options.reportHangsInDebug,
                recordsMetrics: options.captureMetrics,
                appHangs: appHangs
            )
        } else {
            vitals = nil
        }

        queue.setSpecific(key: TracewayClient.queueKey, value: 1)
        // Only a path: nothing is read or written here.
        stateDirectory = resolveStateDirectory()
        // Traceway's providers stay its own: never the global ones
        // (`OpenTelemetry.instance`), so an app's own OpenTelemetry setup,
        // and what libraries record through it, stay the app's.
        var known: [String: AttributeValue] = [:]
        for (key, value) in baseResource() { known[key] = .string(value) }
        let spanProcessor = ControlSpanProcessor(
            route: { [weak self] span in
                self?.observeRequest(span)
                self?.onQueue { self?.routeSpan(span) }
            }
        )
        let provider = TracerProviderBuilder()
            .with(resource: Resource().merging(other: Resource(attributes: known)))
            .add(spanProcessor: spanProcessor)
            .build()
        tracerProvider = provider
        tracer = provider.get(instrumentationName: TracewaySDK.name, instrumentationVersion: TracewaySDK.version)
        sessionsRef = { [weak self] in self?.sessions }
        hangSink.value = { [weak self] hang in self?.reportAppHang(hang) }
    }

    /// The shortest streamed replay segment, whatever `maxBufferFrames`.
    static let minSegmentMs = 5000

    /// Takes the main thread's stack while it is blocked; nil where it
    /// cannot be taken.
    static func mainThreadStack() -> [UInt]? {
        #if canImport(Darwin)
        return MainThreadStack.capture()
        #else
        return nil
        #endif
    }

    /// What an `AppHang` carries of where the app was, read off the main
    /// thread while it is blocked: the screen and session, and the run's
    /// resource for a hang reported by the next run.
    static func hangContext(screen: ScreenState, session: String?, resource: [String: String])
        -> (attributes: [String: String], resource: [String: String]) {
        var attributes: [String: String] = [:]
        for (key, value) in screen.context(nowMs: Clock.nowMs()) { attributes[key] = value.description }
        if let session = session { attributes[Attr.sessionId] = session }
        return (attributes, resource)
    }

    /// Starts a client and makes it the shared one, without making the
    /// calling thread (the main thread at app launch) wait for it. On the
    /// calling thread: the client object, the crash and exception handlers
    /// (a crash is recorded from the first moment), the hooks UIKit wants on
    /// the main thread, and what UIKit says of the device there. On the
    /// client's queue, in the background: storage (state, queued batches,
    /// the restored buffer, an earlier run's crash files), the rest of the
    /// device information, the OpenTelemetry pipeline, the session and the
    /// first poll.
    ///
    /// The client is shared only after that work is queued, so whatever the
    /// app records right after `initialize` is handled after the start, in
    /// order, and nothing is lost. The tracer exists from the first moment;
    /// the two getters that need the started client (`currentSessionId`,
    /// `instanceId`) wait for it when they are read before it is done.
    @discardableResult
    static func start(
        token: String?,
        baseUrl: String? = nil,
        options: TracewayOptions,
        overrides: TracewayTestOverrides? = nil
    ) throws -> TracewayClient {
        let sdkStartMs = AppVitals.monotonicMs()
        startLock.lock()
        defer { startLock.unlock() }
        if let existing = installed {
            if !existing.isShutdown, !existing.isStopping {
                if options.debug || Log.debugEnabled {
                    Log.warn("already running: the options of this initialize call are ignored; call shutdown() first")
                }
                return existing
            }
            // `shutdown` was called and has not finished: the new client
            // waits for it briefly, then takes over its files.
            existing.awaitStopped(timeout: 2)
            existing.supersede()
        }
        Log.debugEnabled = options.debug
        let client = try TracewayClient(token: token, baseUrl: baseUrl, options: options, overrides: overrides)
        markStarted()
        if overrides == nil {
            client.vitals?.watchColdStart(sdkStartMs: sdkStartMs, processStartMs: AppVitals.processStartMonotonicMs())
        }
        let given = overrides?.deviceAttributes
        // What UIKit gives on the main thread only, when this is it.
        let uiFacts = given == nil ? DeviceInfoCollector.uiFacts() : nil
        let starting = Unchecked(client)
        client.queue.async {
            let device = given
                ?? DeviceInfoCollector.collect(uiFacts: uiFacts).merging(DeviceDimensions.collect()) { $1 }
            starting.value.startOnQueue(device: device)
        }
        // Tests read the client's state as soon as `start` returns.
        if overrides?.waitsForStart == true { client.queue.sync {} }
        sharedLock.lock()
        _shared = client
        sharedLock.unlock()
        client.installPlatformHooks()
        if let host = overrides?.vitalsHost { client.vitals?.start(host: host) }
        if let source = overrides?.osLogSource, options.captureLogs {
            client.startLogCapture(OSLogReader(source: source, since: Date(timeIntervalSinceNow: -1)))
        }
        return client
    }

    private func startOnQueue(device: [String: String]) {
        let stateDir = stateDirectory
        store = StateStore(directory: stateDir, destination: routes.traceway?.key ?? routes.bufferDestination)
        store.load()
        replay.budget.store = store
        replay.onBudgetDrop = { [weak self] in self?.scheduleHealth() }
        recordings.onFailure = { [weak self] in self?.onQueue { self?.scheduleHealth() } }

        if let saved = store.get("instanceUid")?.string, let uid = Ids.uuidBytes(saved) {
            instanceUid = uid
        } else {
            instanceUid = Ids.uuidBytes(Ids.uuidv7()) ?? Ids.randomBytes(16)
            store.set("instanceUid", .string(Ids.uuidString(instanceUid)))
        }
        metricsInstallation.value = Ids.uuidString(instanceUid)
        currentInstance.value = Ids.uuidString(instanceUid)

        var appliedHash: [UInt8]?
        if remoteConfigEnabled, let cached = store.get("config")?.object,
           let body = cached["body"]?.string, let hash = cached["hash"]?.string,
           let overlay = try? parseSettingsDocument(body) {
            control.applyRemote(overlay)
            appliedHash = Ids.bytes(hex: hash)
        }
        triggers.setTriggers(control.settings.triggers)

        buildResource(device)
        metricsResource.value = resourceAttributes
        setUpOTel(stateDir)

        // Sessions always run: their id correlates records, samples and keys
        // trigger state. `sessions` only decides whether session records are
        // sent.
        let manager = SessionManager(
            store: store,
            queue: queue,
            inactivityMs: options.effectiveSessionInactivityMs,
            reportingEnabled: { [weak self] in self?.control.settings.sessionsEnabled ?? false },
            onStart: { [weak self] session, resumed in self?.onSessionStart(session, resumed: resumed) },
            onEnd: { [weak self] session, endedAt in self?.onSessionEnd(session, endedAtMs: endedAt) },
            onStoredEnd: { [weak self] session, endedAt in self?.onStoredSessionEnd(session, endedAtMs: endedAt) }
        )
        sessions = manager
        manager.start()

        if let stateDir = stateDir {
            let persistence = BufferPersistence(directory: stateDir, destination: routes.bufferDestination)
            persisted = persistence
            let settings = control.settings
            if settings.persist {
                let restored = persistence.load(
                    sessionId: manager.currentId,
                    maxAgeMs: Int64(settings.bufferMaxAgeSeconds * 1000),
                    maxBytes: settings.bufferMaxBytes
                ).filter { control.canExport($0.signal) }
                if !restored.isEmpty {
                    // Older than anything recorded since the start: they go first.
                    let recent = buffer.snapshot()
                    buffer.clear()
                    for entry in restored + recent { buffer.push(entry) }
                    Log.debug("restored \(restored.count) buffered records")
                }
            } else {
                persistence.clear()
            }
        }

        let diagnostics = diagnosticDirectory
        if diagnostics != nil {
            CrashReporter.discardUnscopedReports(support: supportDirectory(), state: stateDir)
        }
        let crashes = reportEarlierRuns(diagnostics)
        let fatalHang = reportFatalHang(diagnostics)
        // A hang the last run left that cannot be read now stays for a start
        // that can: this run keeps its own hangs in memory, where it would
        // write over that file and remove it.
        appHangs?.setDirectory(AppHangMonitor.leftFatal(directory: diagnostics) ? nil : diagnostics)
        checkLastRunExit(stateDir, crashRecorded: crashes > 0 || fatalHang)

        if remoteConfigEnabled, let endpoints = endpoints {
            let client = OpampClient(
                endpoint: endpoints.opamp,
                headers: ["Authorization": "Bearer \(token ?? "")"],
                instanceUid: instanceUid,
                capabilities: AgentCapabilities.reportsStatus | AgentCapabilities.acceptsRemoteConfig
                    | AgentCapabilities.reportsRemoteConfig | AgentCapabilities.reportsHeartbeat,
                customCapabilities: [
                    "io.traceway.sdk.buffer/v1",
                    "io.traceway.sdk.capture/v1",
                    "io.traceway.sdk.sequence-triggers/v1",
                ],
                describe: { [weak self] in self?.describe() ?? AgentDescription(identifying: [:], nonIdentifying: [:]) },
                onRemoteConfig: { [weak self] config in self?.applyRemoteConfig(config) ?? .failed("stopped") },
                appliedConfigHash: appliedHash,
                onInstanceUidChange: { [weak self] uid in
                    self?.instanceUid = uid
                    self?.metricsInstallation.value = Ids.uuidString(uid)
                    self?.currentInstance.value = Ids.uuidString(uid)
                    self?.store.set("instanceUid", .string(Ids.uuidString(uid)))
                },
                onStopped: { code in Log.warn("remote config stopped (HTTP \(code))") },
                onConnected: { [weak self] in self?.confirmCaptures() },
                onUnsupported: { [weak self] in self?.confirmCaptures() },
                minPollIntervalMs: overrides?.opampMinPollIntervalMs ?? 30_000,
                transport: transport,
                queue: queue
            )
            opamp = client
            client.start()
        }

        started = true
        if options.captureMetrics {
            let settings = control.settings
            metrics.configure(settings.activeMetrics, flushSeconds: settings.metrics.flushSeconds)
            metrics.start()
        }
        control.onChange { [weak self] settings in self?.onSettingsChanged(settings) }
        restoreLocalCaptures()
        onSettingsChanged(control.settings)
        if opamp == nil {
            confirmCaptures()
        }
        outbox?.schedule(afterMs: 2000)
        tracewayOutbox?.schedule(afterMs: 2000)
        startFinished.value = true
        if Log.debugEnabled { Log.debug(startDescription()) }
    }

    /// Returns once the client's queue has started the client. `initialize`
    /// returns before that; what needs the started client waits here, the
    /// first time only, as it waited inside `initialize` before.
    private func awaitStart() {
        guard !startFinished.value, !isOnQueue else { return }
        queue.sync {}
    }

    /// What the SDK does from now on, for the `debug` start line.
    private func startDescription() -> String {
        func list(_ names: [String]) -> String {
            guard names.count > 1, let last = names.last else { return names.first ?? "" }
            return names.dropLast().joined(separator: ", ") + " and " + last
        }
        var streamed: [String] = [], buffered: [String] = [], off: [String] = []
        for signal in ["errors", "messages", "console", "network", "navigation", "userActions", "custom"] {
            switch control.modeFor(signal) {
            case .stream: streamed.append(signal)
            case .buffer: buffered.append(signal)
            case .off: off.append(signal)
            }
        }
        var parts: [String] = []
        if !streamed.isEmpty { parts.append("\(list(streamed)) \(streamed.count == 1 ? "streams" : "stream")") }
        if !buffered.isEmpty {
            parts.append("\(list(buffered)) \(buffered.count == 1 ? "waits" : "wait") on the device for an error or a "
                + "capture (recordAllSessions: true streams them)")
        }
        if !off.isEmpty { parts.append("\(list(off)) off") }
        let replay = options.screenCapture && !standalone
            ? "replay on, up to \(options.effectiveFps) captures a second"
            : "replay off"
        let server = endpoints?.base ?? "standalone (telemetry only)"
        return "started (\(TracewaySDK.version)) for \(server): \(parts.joined(separator: "; ")); \(replay)"
    }

    private var remoteConfigEnabled: Bool { options.remoteConfig && !standalone }

    /// Where the SDK keeps its state, for the platform hooks. Set when the
    /// client is made and never changed: any thread.
    var stateDirectoryForHooks: URL? { stateDirectory }

    private func resolveStateDirectory() -> URL? {
        if let overrides = overrides { return overrides.stateDirectory }
        guard options.persistToDisk else { return nil }
        return supportDirectory()?.appendingPathComponent("traceway_v2")
    }

    func supportDirectory() -> URL? {
        if let overrides = overrides { return overrides.stateDirectory?.deletingLastPathComponent() }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    var diagnosticDirectory: URL? {
        options.persistToDisk ? stateDirectory.map(routes.diagnosticDirectory(in:)) : nil
    }

    var serviceName: String {
        if let name = options.serviceName, !name.isEmpty { return name }
        return Bundle.main.bundleIdentifier ?? "ios-app"
    }

    var serviceVersion: String {
        if !options.version.isEmpty { return options.version }
        if let bundle = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !bundle.isEmpty {
            return bundle
        }
        return "unknown"
    }

    private func buildResource(_ device: [String: String]) {
        var attrs = device
        for (key, value) in baseResource() { attrs[key] = value }
        attrs["service.instance.id"] = Ids.uuidString(instanceUid)
        resourceAttributes = attrs
    }

    /// What describes the app whatever the device and the installation:
    /// known before the client has started. Any thread.
    private func baseResource() -> [String: String] {
        var attrs: [String: String] = [:]
        attrs["service.name"] = serviceName
        attrs["service.version"] = serviceVersion
        attrs["telemetry.sdk.language"] = "swift"
        attrs["traceway.sdk.name"] = TracewaySDK.name
        attrs["traceway.sdk.version"] = TracewaySDK.version
        if let environment = options.environment, !environment.isEmpty {
            attrs["deployment.environment.name"] = environment
        }
        // The SDK's performance numbers arrive as metrics: the server must
        // not count them a second time from the records.
        if options.captureMetrics { attrs["traceway.metrics"] = "aggregated" }
        return attrs
    }

    private func setUpOTel(_ stateDir: URL?) {
        func dir(_ name: String) -> URL? { stateDir?.appendingPathComponent(name) }
        let uptimeMs = overrides?.uptimeMs ?? Outbox.monotonicMs
        var auth: [String: String] = [:]
        if let token = token { auth["Authorization"] = "Bearer \(token)" }
        // Batches queued for Traceway wait in `outbox`; batches for another
        // receiver wait in a directory of their own destinations.
        let tracewayOutbox = endpoints.map {
            Outbox(
                directory: dir("outbox"),
                destinations: [
                    "logs": OtlpDestination(url: $0.logs, headers: auth),
                    "traces": OtlpDestination(url: $0.traces, headers: auth),
                ],
                transport: transport,
                now: uptimeMs
            )
        }
        let external = routes.logs.external || routes.traces.external
        let externalName = external
            ? "outbox-" + Ids.fingerprint64(JSON([routes.logs.key, routes.traces.key]).encoded())
            : nil
        let live: Outbox
        if externalName == nil, let tracewayOutbox = tracewayOutbox {
            live = tracewayOutbox
        } else {
            live = Outbox(
                directory: dir(externalName ?? "outbox"),
                destinations: ["logs": routes.logs, "traces": routes.traces],
                transport: transport,
                now: uptimeMs
            )
        }
        outbox = live
        self.tracewayOutbox = tracewayOutbox === live ? nil : tracewayOutbox
        live.claim()
        self.tracewayOutbox?.claim()
        pruneOutboxes(stateDir, keep: externalName)

        var logExporter = overrides?.logExporter ?? makeLogExporter(routes.logs, outbox: live, transport: transport)
        if routes.splitsLogs, let traceway = routes.traceway, let tracewayOutbox = tracewayOutbox {
            logExporter = RoutingLogExporter(
                inner: logExporter,
                traceway: makeLogExporter(traceway, outbox: tracewayOutbox, transport: transport)
            )
        }
        let spanExporter = overrides?.spanExporter ?? makeSpanExporter(routes.traces, outbox: live, transport: transport)
        let delayMs = min(max(50, options.exportDelayMs), 60_000)
        let logSink = BatchLogRecordProcessor(
            logRecordExporter: logExporter,
            scheduleDelay: Double(delayMs) / 1000
        )
        let spanSink = SpanBatcher(exporter: spanExporter, delayMs: delayMs)
        self.logSink = logSink
        self.spanSink = spanSink
        let router = TelemetryRouter(
            control: control,
            buffer: buffer,
            logSink: logSink,
            spanSink: spanSink,
            logExporter: logExporter,
            spanExporter: spanExporter,
            hooks: self,
            random: overrides?.random ?? { Double.random(in: 0..<1) }
        )
        if stateDir != nil, overrides?.logExporter == nil {
            let issues = self.tracewayOutbox ?? live
            let refused = issues.gate("logs")
            router.persistIssue = { record in
                // The server refused the token or the address and the pause
                // after that is not over: an issue is not written to disk
                // to wait there. It goes with the other records, which are
                // dropped. A crash, and an issue an earlier run left, is
                // written whatever the server said: the next start sends it.
                if refused?.paused == true, record.attributes["traceway.crash"] != .bool(true),
                   record.attributes[Attr.previousRun] != .bool(true) { return false }
                return issues.persist(logs: [record])
            }
            router.sendPersistedIssues = { issues.drainNow() }
        }
        self.router = router

        var resourceValues: [String: AttributeValue] = [:]
        for (key, value) in resourceAttributes { resourceValues[key] = .string(value) }
        let resource = Resource().merging(other: Resource(attributes: resourceValues))
        let logProcessor = ControlLogProcessor(
            route: { [weak self] record in self?.onQueue { self?.router?.routeLog(record) } },
            sink: { [weak self] in self?.logSink }
        )
        let loggerProvider = LoggerProviderBuilder()
            .with(resource: resource)
            .with(processors: [logProcessor])
            .build()
        self.loggerProvider = loggerProvider
        logger = loggerProvider.loggerBuilder(instrumentationScopeName: TracewaySDK.name)
            .setInstrumentationVersion(TracewaySDK.version)
            .build()
        // The tracer was made with the client; from here on its spans are
        // made under the whole resource.
        startedResource = resource
        tracerProvider?.updateActiveResource(resource)
    }

    /// A finished span, on the client's queue (so after the start): one
    /// begun before the client had started is given the client's resource.
    private func routeSpan(_ finished: SpanData) {
        var span = finished
        if let resource = startedResource, span.resource.attributes["service.instance.id"] == nil {
            span.settingResource(resource)
        }
        router?.routeSpan(span)
    }

    /// Queues of receivers no longer configured: nothing would send them.
    private func pruneOutboxes(_ stateDir: URL?, keep: String?) {
        guard let stateDir = stateDir,
              let names = try? FileManager.default.contentsOfDirectory(atPath: stateDir.path)
        else { return }
        for name in names where name.hasPrefix("outbox-") && name != keep {
            try? FileManager.default.removeItem(at: stateDir.appendingPathComponent(name))
        }
    }

    /// Signals left by an earlier run for these receivers, under that run's session.
    @discardableResult
    private func reportEarlierRuns(_ stateDir: URL?) -> Int {
        let pending = CrashReporter.takePendingCrashes(baseDir: stateDir)
        for crash in pending {
            // MetricKit's report of the same crash is not sent again.
            recordExit(ExitLedgerEntry(kind: .signal, signal: crash.signal, ms: crash.recordedAtMs))
            // The crashed run is described by its own resource (its app and
            // OS version), as when it would have sent the crash itself; the
            // rest of what it knew are the record's attributes. Only session
            // events carry the session's start.
            var resource = resourceAttributes
            var attributes: [String: AttributeValue] = [:]
            for (key, value) in crash.attributes ?? [:] where key != Attr.sessionStartedAt {
                if resourceAttributes[key] != nil || TracewayClient.describesTheRun(key) {
                    resource[key] = value
                } else {
                    attributes[key] = .string(value)
                }
            }
            if crash.attributes?["service.version"] == nil, let version = crash.appVersion, !version.isEmpty {
                resource["service.version"] = version
            }
            attributes["exception.type"] = .string(crash.header)
            attributes["exception.stacktrace"] = .string(crash.stackTrace)
            attributes["exception.escaped"] = .bool(true)
            attributes["traceway.crash"] = .bool(true)
            attributes[Attr.exceptionId] = .string(Ids.uuidv4())
            emitEarlierRun(eventName: Events.exception, severity: .fatal, attributes: attributes,
                           resource: resource, time: Clock.date(ms: crash.recordedAtMs))
            if options.captureMetrics { metrics.crash() }
        }
        return pending.count
    }

    /// Keys of what describes a run (the app, the OS, the device), which a
    /// crash record keeps among its attributes.
    private static func describesTheRun(_ key: String) -> Bool {
        ["service.", "os.", "device.", "screen.", "runtime.", "telemetry.", "deployment.", "traceway.sdk."]
            .contains { key.hasPrefix($0) }
    }

    // MARK: - Threading

    var isOnQueue: Bool { DispatchQueue.getSpecific(key: TracewayClient.queueKey) != nil }

    /// Runs `work` on the client's queue: now when already there, else soon.
    func onQueue(_ work: @escaping () -> Void) {
        if isOnQueue {
            work()
        } else {
            let job = Unchecked(work)
            queue.async { job.value() }
        }
    }

    /// Runs `work` on the client's queue and waits for it.
    func onQueueSync<T>(_ work: () -> T) -> T {
        isOnQueue ? work() : queue.sync(execute: work)
    }

    // MARK: - Public API

    /// The id this installation reports to the server (`service.instance.id`),
    /// usable to target it from the dashboard.
    ///
    /// Read without waiting for the client's queue (it may be writing a
    /// batch or assembling a clip); only a read right after `initialize`
    /// waits, until the client has started.
    public var instanceId: String {
        awaitStart()
        return currentInstance.value
    }

    /// The current session, or nil before the SDK started. Read as
    /// `instanceId` is.
    public var currentSessionId: String? {
        awaitStart()
        return currentSession.value
    }

    /// Reports an error as an issue, with the stack of the caller and the
    /// screen it happened on.
    @inline(never)
    public func captureException(_ error: Error, attributes: [String: String] = [:]) {
        let stack = Array(Thread.callStackReturnAddresses.map { UInt(truncating: $0) }.dropFirst(1))
        captureException(error, callStack: stack, attributes: attributes)
    }

    func captureException(_ error: Error, callStack: [UInt], attributes: [String: String] = [:]) {
        let spanContext = OpenTelemetry.instance.contextProvider.activeSpan?.context
        let (type, message) = StackTraceFormatter.errorTypeAndMessage(error)
        var attrs = screen.context(nowMs: Clock.nowMs())
        for (key, value) in attributes { attrs[key] = .string(value) }
        guard !ignored(type: type, message: message ?? "") else { return }
        let header = StackTraceFormatter.format(type: type, message: message, frames: [])
        let trace = CrashRecordStore.renderWireTrace(
            header: header,
            arch: BinaryImages.currentArch(),
            images: BinaryImages.capture(),
            addresses: callStack,
            refreshOnMiss: true
        )
        guard reports(TracewayCapturedError(
            error: error, type: type, message: message ?? "", isMessage: false,
            attributes: TracewayClient.strings(attrs), stackTrace: trace
        )) else { return }
        attrs["exception.type"] = .string(type)
        if let message = message { attrs["exception.message"] = .string(message) }
        attrs["exception.stacktrace"] = .string(trace)
        attrs[Attr.exceptionId] = .string(Ids.uuidv4())
        let now = Date()
        // The lines the app logged until now are read first: they are this
        // exception's breadcrumbs.
        afterLogs {
            self.emit(eventName: Events.exception, severity: .error, attributes: attrs, time: now, spanContext: spanContext)
        }
    }

    #if canImport(ObjectiveC)
    /// An uncaught NSException, on the crashing thread: recorded and written
    /// to disk before this returns, then sent for up to `timeout` seconds.
    func captureFatalException(_ exception: NSException, timeout: TimeInterval = 2) {
        if options.captureMetrics {
            // Counted whatever the filters say, and on disk before the
            // process ends; sent with the flush below, or by the next start.
            metrics.crash()
            metrics.flush(final: true)
            metricsStore.value.flush()
        }
        // A crash that ends the process is always reported: neither `ignoreErrors` (its default `timeout`
        // pattern would hide real crashes) nor app code in `beforeCapture`, which must not run while the
        // process is going down, decides about it. The same as the Android SDK.
        let type = exception.name.rawValue
        var attrs = screen.context(nowMs: Clock.nowMs())
        let header = StackTraceFormatter.format(type: type, message: exception.reason, frames: [])
        let trace = CrashRecordStore.renderWireTrace(
            header: header,
            arch: BinaryImages.currentArch(),
            images: BinaryImages.capture(),
            addresses: exception.callStackReturnAddresses.map { UInt(truncating: $0) },
            refreshOnMiss: true
        )
        attrs["exception.type"] = .string(type)
        attrs["exception.stacktrace"] = .string(trace)
        attrs["exception.escaped"] = .bool(true)
        attrs["traceway.crash"] = .bool(true)
        attrs[Attr.exceptionId] = .string(Ids.uuidv4())
        if let reason = exception.reason { attrs["exception.message"] = .string(reason) }
        let now = Date()
        let lines = readLogsNow(timeout: 0.5)
        onQueueSync {
            emitLogLines(lines)
            emit(eventName: Events.exception, severity: .fatal, attributes: attrs, time: now)
            // The runtime ends the process with SIGABRT next.
            recordExit(ExitLedgerEntry(kind: .exception, signal: MetricKitDiagnostics.sigabrt, ms: Clock.ms(now)))
            saveTriggerProgress(now: true)
        }
        store.flush()
        flush(timeout: timeout)
    }
    #endif

    /// Reports a message as an issue, with the screen it was sent from.
    public func captureMessage(_ message: String, attributes: [String: String] = [:]) {
        let spanContext = OpenTelemetry.instance.contextProvider.activeSpan?.context
        var attrs = screen.context(nowMs: Clock.nowMs())
        for (key, value) in attributes { attrs[key] = .string(value) }
        guard !ignored(type: nil, message: message) else { return }
        guard reports(TracewayCapturedError(
            error: nil, type: nil, message: message, isMessage: true,
            attributes: TracewayClient.strings(attrs), stackTrace: nil
        )) else { return }
        attrs[Attr.exceptionId] = .string(Ids.uuidv4())
        let now = Date()
        onQueue {
            self.emit(eventName: Events.message, severity: .info, body: message, attributes: attrs, time: now,
                      spanContext: spanContext)
        }
    }

    /// Whether `ignoreErrors` (or the default list) matches the issue's
    /// first line.
    private func ignored(type: String?, message: String) -> Bool {
        let line = ignoreLine(type: type, message: message)
        guard (options.ignoreErrors ?? TracewayOptions.defaultIgnoreErrors).contains(where: { $0.matches(line) })
        else { return false }
        Log.debug("dropped \(shortened(line)): it matches ignoreErrors"
            + (options.ignoreErrors == nil ? " (defaultIgnoreErrors)" : "") + "; pass ignoreErrors: [] to report it")
        return true
    }

    private static let inBeforeCapture = "app.traceway.beforeCapture"

    /// Whether `beforeCapture` lets the issue through. One that throws
    /// keeps it: a bug in the callback must not hide the app's errors. An
    /// issue the callback captures itself (directly, or through code that
    /// reports to Traceway) is kept without asking it again, which would
    /// recurse until the stack overflowed.
    private func reports(_ captured: TracewayCapturedError) -> Bool {
        guard let before = options.beforeCapture else { return true }
        let thread = Thread.current.threadDictionary
        if thread[TracewayClient.inBeforeCapture] != nil { return true }
        thread[TracewayClient.inBeforeCapture] = true
        defer { thread.removeObject(forKey: TracewayClient.inBeforeCapture) }
        let kept = guarded("beforeCapture", fallback: true) { try before(captured) }
        if !kept {
            Log.debug("dropped \(shortened(ignoreLine(type: captured.type, message: captured.message))): "
                + "beforeCapture returned false")
        }
        return kept
    }

    private static func strings(_ attributes: [String: AttributeValue]) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in attributes { out[key] = value.description }
        return out
    }

    /// A line for the session timeline (signal `console`) at `level`, with
    /// `log.source: api` and the given attributes.
    public func log(_ message: String, level: TracewayLogLevel = .info, attributes: [String: String] = [:]) {
        let spanContext = OpenTelemetry.instance.contextProvider.activeSpan?.context
        var attrs: [String: AttributeValue] = [:]
        for (key, value) in attributes { attrs[key] = .string(value) }
        attrs["log.source"] = .string("api")
        let now = Date()
        onQueue {
            self.emit(eventName: nil, severity: level.severity, body: message, attributes: attrs, time: now,
                      spanContext: spanContext)
        }
    }

    @available(*, deprecated, renamed: "log(_:level:attributes:)")
    public func log(_ message: String, severity: TracewayLogLevel) {
        log(message, level: severity)
    }

    /// Records a custom breadcrumb, shown on the session timeline.
    public func recordAction(category: String, name: String, data: [String: Any]? = nil) {
        var attrs: [String: AttributeValue] = [
            "traceway.action.category": .string(category),
            "traceway.action.name": .string(name),
        ]
        if let data = data, !data.isEmpty {
            if let encoded = foundationJSONData(data, options: [.sortedKeys]) {
                attrs["traceway.action.data"] = .string(String(decoding: encoded, as: UTF8.self))
            } else {
                attrs["traceway.action.data"] = .string("\(data)")
            }
        }
        let now = Date()
        onQueue {
            self.sessions?.markActivity()
            self.emit(eventName: Events.action, severity: .info, attributes: attrs, time: now)
        }
    }

    /// Emits a named product event, e.g. `checkout_failed`. Triggers can
    /// match it by `event.name`.
    public func track(_ eventName: String, attributes: [String: Any] = [:]) {
        guard !eventName.isEmpty else { return }
        var attrs: [String: AttributeValue] = [:]
        for (key, value) in attributes { attrs[key] = TracewayClient.attribute(value) }
        let now = Date()
        onQueue { self.emit(eventName: eventName, severity: .info, attributes: attrs, time: now) }
    }

    static func attribute(_ value: Any) -> AttributeValue {
        switch value {
        case let v as String: return .string(v)
        case let v as Bool: return .bool(v)
        case let v as Int: return .int(v)
        case let v as Double: return .double(v)
        case let v as Float: return .double(Double(v))
        case let v as AttributeValue: return v
        default: return .string("\(value)")
        }
    }

    /// Sets an attribute attached to every later record and reported to the
    /// server for remote-config targeting (`user.id`, a plan, a cohort).
    public func setAttribute(_ key: String, _ value: String) {
        guard !key.isEmpty else { return }
        onQueue {
            if self.globalAttributes[key] == nil, self.globalAttributes.count >= maxGlobalAttributes { return }
            guard self.globalAttributes[key] != value else { return }
            self.globalAttributes[key] = value
            self.attributesChanged()
        }
    }

    public func setAttributes(_ attributes: [String: String]) {
        for (key, value) in attributes { setAttribute(key, value) }
    }

    public func removeAttribute(_ key: String) {
        onQueue {
            if self.globalAttributes.removeValue(forKey: key) != nil { self.attributesChanged() }
        }
    }

    public func clearAttributes() {
        onQueue {
            guard !self.globalAttributes.isEmpty else { return }
            self.globalAttributes.removeAll()
            self.attributesChanged()
        }
    }

    private func attributesChanged() {
        scheduleRefresh()
        updateCrashMetadata()
    }

    /// Records that the app shows `path`, for routers and SwiftUI navigation
    /// that no view controller reports.
    public func recordNavigation(_ path: String, action: String = "push", from: String? = nil, route: String? = nil) {
        recordNavigation(to: path, action: action, from: from, route: route, time: Date())
    }

    /// `displayStartMs` is when the screen began to load or appear (Unix ms),
    /// when that was before the navigation is reported.
    func recordNavigation(to path: String, action: String, from: String?, route: String? = nil, time: Date,
                          displayStartMs: Int64? = nil) {
        // A removal takes a screen away without the user arriving anywhere,
        // as on the other SDKs: it is on the timeline, and the screen stays.
        let arrived = action != "remove"
        // The screen changes now, on the caller's thread: an issue captured
        // right after names the screen it happened on.
        // (An empty path changes nothing and reads the screen as it is.)
        let shown = screen.navigated(to: arrived ? path : "", atMs: Clock.ms(time), route: arrived ? route : nil)
        if arrived {
            vitals?.navigated(path.isEmpty ? nil : ScreenState.template(route) ?? normalizePath(path), action: action,
                              timeMs: displayStartMs ?? Clock.ms(time))
        }
        onQueue {
            self.sessions?.markActivity()
            var attrs: [String: AttributeValue] = [
                "url.full": .string(arrived ? path : ""),
                "navigation.action": .string(action),
                // The session timeline labels a navigation by this.
                "browser.navigation.type": .string(action),
            ]
            if arrived { attrs["navigation.to"] = .string(path) }
            if let from = from { attrs["navigation.from"] = .string(from) }
            if let name = shown.name { attrs["app.screen.name"] = .string(name) }
            if let route = shown.route { attrs["app.screen.route"] = .string(route) }
            self.emit(eventName: Events.navigation, severity: .info, attributes: attrs, time: time)
        }
    }

    /// Names the current screen by its route template (`/orders/:id`):
    /// issues and navigation records carry it as `app.screen.route`, and
    /// metrics group by it instead of by the path with its ids folded, until
    /// the app reaches another screen. Nil removes it.
    public func setRoute(_ template: String?) {
        screen.setRoute(template)
        if let route = screen.route { vitals?.routeNamed(route) }
    }

    // MARK: - Metrics

    /// The screen on top shows everything it loads: ends its time to full
    /// display (`app.screen.ttfd`).
    public func reportFullyDisplayed() {
        vitals?.fullyDisplayed()
    }

    /// Observes `value` of an app-defined distribution, e.g.
    /// `checkout.duration`. Names are `[a-z][a-z0-9_.]`, up to 63
    /// characters, outside `app.`, `browser.`, `traceway.` and `custom.`;
    /// at most two dimensions, values as text.
    public func metric(_ name: String, value: Double, dimensions: [String: Any] = [:]) {
        guard options.captureMetrics else { return }
        metrics.metric(name, value, dims: dimensions)
    }

    /// Adds `n` to an app-defined counter, with the names and dimensions of
    /// `metric`.
    public func count(_ name: String, n: Double = 1, dimensions: [String: Any] = [:]) {
        guard options.captureMetrics else { return }
        metrics.count(name, n, dims: dimensions)
    }

    /// Sets an app-defined dimension on every metric from now on
    /// (`custom.<key>`), at most two keys; nil removes it.
    public func setMetricDimension(_ key: String, _ value: String?) {
        metrics.setDimension(key, value)
    }

    /// The current screen as a metrics dimension: its route template, or
    /// its path with ids folded.
    static func metricsScreen(_ screen: ScreenState) -> String? {
        if let route = screen.route { return route }
        guard let name = screen.name, !name.isEmpty else { return nil }
        return normalizePath(name)
    }

    /// A finished request span (the URLSession instrumentation's, or a client
    /// span of the app's own) as `app.request.*`. Any thread.
    func observeRequest(_ span: SpanData) {
        guard options.captureMetrics, span.kind == .client else { return }
        let attributes = span.attributes
        guard attributes["http.request.method"] != nil || attributes["http.method"] != nil,
              let url = (attributes["url.full"] ?? attributes["http.url"])?.description
        else { return }
        let status = (attributes["http.response.status_code"] ?? attributes["http.status_code"])
            .flatMap { Int($0.description) }
        let failed = attributes["error.type"] != nil || (status ?? 0) <= 0 || (status ?? 0) >= 400
        let bytes = attributes["http.response.body.size"].flatMap { Int64($0.description) }
        let ms = max(0, span.endTime.timeIntervalSince(span.startTime) * 1000)
        metrics.request(url, ms: ms, failed: failed, responseBytes: bytes)
    }

    /// One blocking upload of a metrics payload, gzipped where zlib is
    /// there: the HTTP status, 0 without an answer.
    static func postMetrics(_ body: Data, to destination: OtlpDestination, transport: HTTPTransport) -> Int {
        var headers = destination.headers
        headers["Content-Type"] = "application/x-protobuf"
        var payload = body
        if let compressed = Gzip.compress(body) {
            payload = compressed
            headers["Content-Encoding"] = "gzip"
        }
        let status = Locked(0)
        let done = DispatchSemaphore(value: 0)
        transport.post(url: destination.url, headers: headers, body: payload, timeout: 20) { result in
            status.value = result.statusCode
            done.signal()
        }
        _ = done.wait(timeout: .now() + 25)
        return status.value
    }

    /// Starts an interaction named `name`: a span (`traceway.interaction`)
    /// that requests made in its `run` are children of. One started inside
    /// another's `run` is its child.
    public func startInteraction(_ name: String, attributes: [String: Any] = [:]) -> TracewayInteraction {
        // The tracer is made with the client and never changes.
        guard !name.isEmpty, !isShutdown, let tracer = tracer else {
            return TracewayInteraction(span: nil, client: self)
        }
        let builder = tracer.spanBuilder(spanName: name).setSpanKind(spanKind: .internal)
        builder.setAttribute(key: "traceway.interaction", value: true)
        for (key, value) in attributes where !key.isEmpty {
            builder.setAttribute(key: key, value: TracewayClient.attribute(value))
        }
        return TracewayInteraction(span: builder.startSpan(), client: self)
    }

    /// Asks the server for collection settings now instead of at the next poll.
    public func refreshConfig() {
        onQueue { self.opamp?.refresh() }
    }

    /// Notes user activity so the session's inactivity timeout restarts.
    func markActivity() {
        onQueue { self.sessions?.markActivity() }
    }

    /// The OpenTelemetry tracer of this installation: spans made with it are
    /// routed like the SDK's own (requests as `network`, others `custom`).
    public var openTelemetryTracer: Tracer? { tracer }

    // MARK: - Flushing

    /// The longest `flush` waits on the main thread, whatever its timeout:
    /// a main thread blocked longer is a hang the system may end the app
    /// for. The same on Android.
    static let mainThreadFlushLimit: TimeInterval = 2

    /// How long a `flush` or `shutdown` asked to wait `timeout` seconds
    /// (nil: until done) waits: that long, and never longer than
    /// `mainThreadFlushLimit` on the main thread.
    static func waitLimit(_ timeout: TimeInterval?, onMainThread: Bool) -> TimeInterval? {
        onMainThread ? min(timeout ?? mainThreadFlushLimit, mainThreadFlushLimit) : timeout
    }

    /// Sends everything that is ready now: queued records, replay clips and
    /// telemetry that failed earlier, waiting at most `timeout` seconds (10
    /// by default, as on Android; nil waits until done), and at most 2
    /// seconds on the main thread. Telemetry held in the ring buffer stays
    /// there.
    public func flush(timeout: TimeInterval? = 10) {
        if isOnQueue {
            flushSession {}
            return
        }
        let limit = TracewayClient.waitLimit(timeout, onMainThread: Thread.isMainThread)
        let started = DispatchTime.now()
        awaitLogReads(timeout: min(0.5, max(0, limit ?? 0.5)))
        let done = DispatchSemaphore(value: 0)
        queue.async { self.flushSession { done.signal() } }
        if let limit = limit {
            _ = done.wait(timeout: started + max(0, limit))
        } else {
            done.wait()
        }
    }

    /// `flushAll` after the current session's counters went out
    /// (`sendSessionUpdate`), once the replay clips under way are counted.
    /// On the client's queue.
    private func flushSession(_ completion: @escaping () -> Void) {
        replay.afterEncodes { [weak self] in
            guard let self = self, !self.isShutdown else { return completion() }
            self.sendSessionUpdate()
            self.flushAll(completion)
        }
    }

    /// On the client's queue; `completion` runs on it once everything that
    /// was ready has been handed over and the outboxes were drained.
    func flushAll(_ completion: @escaping () -> Void) {
        flushTimer?.cancel()
        flushTimer = nil
        saveTriggerProgress(now: true)
        let group = DispatchGroup()
        if let spanSink = spanSink {
            group.enter()
            spanSink.flush { group.leave() }
        }
        if let router = router {
            group.enter()
            router.settle { group.leave() }
        }
        if let logSink = logSink {
            group.enter()
            let sink = Unchecked(logSink)
            DispatchQueue.global(qos: .utility).async {
                sink.value.forceFlush(timeout: 20)
                group.leave()
            }
        }
        group.enter()
        replay.drain { group.leave() }
        group.enter()
        let metrics = self.metrics
        DispatchQueue.global(qos: .utility).async {
            metrics.flush()
            metrics.awaitUploads(timeoutMs: 20_000)
            group.leave()
        }
        group.notify(queue: queue) {
            // Batches that failed just now are in the outboxes.
            let drained = DispatchGroup()
            for box in [self.outbox, self.tracewayOutbox].compactMap({ $0 }) {
                drained.enter()
                box.drain { drained.leave() }
            }
            drained.enter()
            self.persistBuffer { drained.leave() }
            drained.notify(queue: self.queue) {
                self.store.flush()
                completion()
            }
        }
    }

    /// Flushes and stops the SDK, waiting up to 10 seconds; on the main
    /// thread at most 2, as `flush` does (a longer block there is a hang the
    /// system may end the app for), and the rest of the shutdown finishes
    /// in the background. A new `Traceway.initialize` starts it again, also
    /// while this one finishes. Calls while a shutdown is under way wait
    /// for that one. From the call on the SDK is off for the app:
    /// `TracewayClient.shared` is nil and `Traceway`'s calls do nothing.
    public func shutdown() {
        shutdownLock.lock()
        let first = !stoppingState
        if first {
            stoppingState = true
            stopped.enter()
        }
        shutdownLock.unlock()
        stopProcessCapture()
        if first { stop() }
        awaitStopped(timeout: TracewayClient.waitLimit(10, onMainThread: Thread.isMainThread) ?? 10)
    }

    /// Waits up to `timeout` seconds for a shutdown under way.
    func awaitStopped(timeout: TimeInterval) {
        guard !isOnQueue else { return }
        _ = stopped.wait(timeout: .now() + timeout)
    }

    /// A newer client takes over this one's files while this one is still
    /// shutting down: from now on it records nothing and writes none of
    /// them (its state, its queued batches, its buffer), so the two never
    /// overwrite or send the same thing.
    private func supersede() {
        isShutdown = true
        stopProcessCapture()
        store.seal()
        outbox?.dispose()
        tracewayOutbox?.dispose()
    }

    private func stop() {
        let done = stopped
        onQueue {
            guard !self.isShutdown else {
                done.leave()
                return
            }
            // An exception captured just before the shutdown waits for the
            // read of the unified log: it is recorded now, without the
            // lines still unread, or it would find the client stopped.
            self.runLogWaiters()
            // The next run must not take this one's end for a crash.
            self.runShutDown()
            self.stopLogCapture()
            // Shutdown can fall between expiry and the next session check.
            self.sessions?.check()
            // What a streaming session recorded since its last segment goes
            // up with the last flush, under the session, as when it ends.
            if let session = self.sessions?.current { self.replay.onSessionEnd(session.id) }
            // Nothing more is captured while the last flush runs (it can
            // take seconds); a client that takes over starts its own.
            self.replay.stop()
            if let session = self.sessions?.current {
                self.emitSessionEnd(session, endedAtMs: Clock.nowMs())
                // The session may go on after a restart: its memory is
                // observed when it ends.
                if self.options.captureMetrics { self.memoryPeaks.remember(session.id) }
            }
            self.vitals?.stop()
            self.flushAll {
                self.metrics.stop()
                self.isShutdown = true
                self.sessions?.stop(ended: true)
                self.currentSession.value = nil
                self.opamp?.stop()
                self.replay.stop()
                // The final flush has completed. A scheduled retry must not
                // send frames from this client after shutdown.
                self.replay.discardRecorded()
                for timer in [self.refreshTimer, self.overrideTimer, self.progressTimer, self.flushTimer,
                              self.healthTimer] {
                    timer?.cancel()
                }
                self.store.flush()
                self.uninstallPlatformHooks()
                DispatchQueue.global(qos: .utility).async {
                    _ = self.logSink?.shutdown(explicitTimeout: 5)
                    self.tracerProvider?.shutdown()
                    // After the processors' last export: a batch that fails then
                    // is still queued on disk for the next start.
                    self.outbox?.dispose()
                    self.tracewayOutbox?.dispose()
                    TracewayClient.sharedLock.lock()
                    if TracewayClient._shared === self { TracewayClient._shared = nil }
                    TracewayClient.sharedLock.unlock()
                    done.leave()
                }
            }
        }
    }

    /// An error should not wait for the batch delay: the app may be about to
    /// die.
    private func flushSoon() {
        guard flushTimer == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.flushTimer = nil
            (self.tracewayOutbox ?? self.outbox)?.drain()
            let sink = Unchecked(self.logSink)
            DispatchQueue.global(qos: .utility).async { sink.value?.forceFlush(timeout: 20) }
            self.spanSink?.flush()
        }
        flushTimer = work
        queue.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
    }

    // MARK: - Lifecycle

    /// The app returned to the foreground.
    func appResumed() {
        onQueue {
            guard !self.isShutdown else { return }
            self.runForeground(true)
            self.sessions?.markActivity()
            self.opamp?.poll()
            self.outbox?.drain()
            self.tracewayOutbox?.drain()
        }
    }

    /// The app went to the background, where it may be killed: what is
    /// ready leaves, and the buffer and trigger progress are saved.
    func appPaused(_ completion: @escaping () -> Void) {
        onQueue {
            guard !self.isShutdown else {
                completion()
                return
            }
            self.replay.onPaused()
            // The app may be killed here: if it is not opened again in time,
            // its next start ends the session as it was left now.
            self.sessions?.paused()
            self.runForeground(false)
            self.settlePendingExit()
            if self.options.captureMetrics, self.started {
                self.memoryPeaks.remember(self.sessions?.currentId)
                // Stored before it is sent: the app may not live to see the answer.
                self.metrics.flush(final: true)
            }
            // What the app logged since the last read goes with the rest.
            self.afterLogs(for: .background) { self.flushSession(completion) }
        }
    }

    // MARK: - Emission

    /// Emits a log record. `spanContext` is the span active where the
    /// record was made (an interaction's), read on that thread.
    func emit(
        eventName: String?,
        severity: Severity?,
        body: String? = nil,
        attributes: [String: AttributeValue] = [:],
        time: Date? = nil,
        spanContext: SpanContext? = nil
    ) {
        guard !isShutdown, let logger = logger else { return }
        emitDepth += 1
        defer { emitDepth -= 1 }
        let builder = logger.logRecordBuilder()
        if let spanContext = spanContext { _ = builder.setSpanContext(spanContext) }
        if let eventName = eventName { _ = builder.setEventName(eventName) }
        if let severity = severity { _ = builder.setSeverity(severity) }
        if let body = body { _ = builder.setBody(.string(body)) }
        if !attributes.isEmpty { _ = builder.setAttributes(attributes) }
        _ = builder.setTimestamp(time ?? Date())
        builder.emit()
    }

    /// A record of an earlier run (a crash it left on disk), under that
    /// run's resource. On the client's queue.
    /// Mark it as an earlier run's to keep it out of this run's session,
    /// global attributes and triggers.
    private func emitEarlierRun(eventName: String, severity: Severity, attributes: [String: AttributeValue],
                                resource: [String: String], time: Date) {
        guard !isShutdown, let router = router else { return }
        var values: [String: AttributeValue] = [:]
        for (key, value) in resource { values[key] = .string(value) }
        var attributes = attributes
        attributes[Attr.previousRun] = .bool(true)
        router.routeLog(ReadableLogRecord(
            resource: Resource().merging(other: Resource(attributes: values)),
            instrumentationScopeInfo: InstrumentationScopeInfo(name: TracewaySDK.name, version: TracewaySDK.version),
            timestamp: time,
            observedTimestamp: Date(),
            severity: severity,
            attributes: attributes,
            eventName: eventName
        ))
    }

    private func emitSessionEnd(_ session: SessionInfo, endedAtMs: Int64) {
        guard reportedSessions.remove(session.id) != nil else { return }
        emit(eventName: Events.sessionEnd, severity: .info, attributes: sessionAttributes(session),
             time: Clock.date(ms: endedAtMs))
        lastSessionEvent = nil
        store.set(TracewayClient.sessionEventKey, nil)
    }

    /// Where the attributes of the current session's last event are kept,
    /// for a later run that has to end it.
    static let sessionEventKey = "sessionEvent"
    /// A session older than this when the app is opened again is not ended
    /// then: the server closed it long ago, and may have deleted it.
    static let storedSessionEndMaxAgeMs: Int64 = 24 * 60 * 60 * 1000

    /// A session event of `session` with `attributes` went out: kept, with
    /// the global attributes the router adds and this run's version, so
    /// that a later run can end the session as it was.
    private func noteSessionEvent(_ session: SessionInfo, _ attributes: [String: AttributeValue]) {
        lastSessionEvent = (session.id, attributes, globalAttributes)
        var saved: [String: JSON] = [:]
        for (key, value) in globalAttributes { saved[key] = .string(value) }
        for (key, value) in attributes {
            switch value {
            case .string(let v): saved[key] = .string(v)
            case .int(let v): saved[key] = JSON(v)
            case .double(let v): saved[key] = JSON(v)
            case .bool(let v): saved[key] = .bool(v)
            default: break
            }
        }
        var record: [String: JSON] = ["id": .string(session.id), "attributes": .object(saved)]
        for key in ["service.version", "os.version", "os.major"] {
            if let value = resourceAttributes[key] { record[key] = .string(value) }
        }
        store.set(TracewayClient.sessionEventKey, .object(record))
    }

    /// The app may not come back (it went to the background, or flushes):
    /// send changed counters or global attributes and keep them with the
    /// session on disk, along with its memory peak so far.
    private func sendSessionUpdate() {
        guard let manager = sessions, let session = manager.current else { return }
        manager.save()
        if options.captureMetrics, started { memoryPeaks.remember(session.id) }
        guard reportedSessions.contains(session.id) else { return }
        let attributes = sessionAttributes(session)
        if let last = lastSessionEvent, last.id == session.id,
           last.attributes == attributes, last.globals == globalAttributes { return }
        emit(eventName: Events.sessionUpdate, severity: .info, attributes: attributes)
        noteSessionEvent(session, attributes)
    }

    /// The session an earlier run was killed in expired before this start:
    /// it is ended now, at the time the app left it, with the counters kept
    /// with it and the attributes and version it had. Its memory peak is
    /// reported when the new session starts (`MemoryPeaks.settle`).
    private func onStoredSessionEnd(_ session: SessionInfo, endedAtMs: Int64) {
        let saved = store.get(TracewayClient.sessionEventKey)?.object
        store.set(TracewayClient.sessionEventKey, nil)
        // The SDK keeps a session id for correlation even when reporting is
        // disabled. Only an event saved for this id proves it was reported.
        guard control.settings.sessionsEnabled,
              let saved = saved, saved["id"]?.string == session.id,
              Clock.nowMs() - endedAtMs <= TracewayClient.storedSessionEndMaxAgeMs
        else { return }
        var attributes: [String: AttributeValue] = [:]
        var resource = resourceAttributes
        for (key, value) in saved["attributes"]?.object ?? [:] {
            if let text = value.string {
                attributes[key] = .string(text)
            } else if let flag = value.bool {
                attributes[key] = .bool(flag)
            } else if let number = value.int {
                attributes[key] = .int(number)
            } else if let number = value.number {
                attributes[key] = .double(number)
            }
        }
        for key in ["service.version", "os.version", "os.major"] {
            if let value = saved[key]?.string { resource[key] = value }
        }
        attributes[Attr.sessionId] = .string(session.id)
        attributes[Attr.sessionStartedAt] = .int(Int(session.startedAtMs))
        for (key, value) in replay.budget.snapshot(session.id) { attributes[key] = .int(value) }
        emitEarlierRun(eventName: Events.sessionEnd, severity: .info, attributes: attributes, resource: resource,
                       time: Clock.date(ms: endedAtMs))
    }

    /// What every session event carries: the session, how much of its
    /// diagnostic budget replay used, what was dropped, and the images
    /// policy it started with, shown on the session page.
    private func sessionAttributes(_ session: SessionInfo) -> [String: AttributeValue] {
        var attrs: [String: AttributeValue] = [
            Attr.sessionId: .string(session.id),
            Attr.sessionStartedAt: .int(Int(session.startedAtMs)),
            "traceway.replay.failed_segments": .int(recordings.failedSegments),
            "traceway.context.evicted": .int(buffer.evictedCount),
            "traceway.error.suppressed_total": .int(suppressedErrorsTotal),
        ]
        let images = sessionImages.flatMap { $0.id == session.id ? $0.policy : nil } ?? control.settings.replayImages
        attrs["traceway.replay.images"] = .string(images.rawValue)
        for (key, value) in replay.budget.snapshot(session.id) { attrs[key] = .int(value) }
        // How the screen capture kept up: its median rate and the ticks it
        // dropped (a capture under way, the main thread's time bank spent).
        if let stats = replay.captureStats, stats.captures > 0 {
            if let rate = stats.medianRate { attrs["traceway.replay.capture_rate"] = .double((rate * 10).rounded() / 10) }
            attrs["traceway.replay.dropped_captures"] = .int(stats.dropped)
        }
        return attrs
    }

    /// Tells the server that the SDK dropped data (the session's budget ran
    /// out, errors were suppressed, replay segments failed), as the browser
    /// SDK does: at most once per period, which starts at a second and
    /// doubles up to five minutes. The first report of a session also
    /// updates the session's row.
    private func scheduleHealth() {
        guard healthTimer == nil, !isShutdown else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.healthTimer = nil
            let session = self.sessions?.current
            var attrs: [String: AttributeValue] = [
                "traceway.error.suppressed_total": .int(self.suppressedErrorsTotal),
                "traceway.context.evicted": .int(self.buffer.evictedCount),
                "traceway.replay.failed_segments": .int(self.recordings.failedSegments),
            ]
            for (key, value) in self.replay.budget.snapshot(session?.id) { attrs[key] = .int(value) }
            self.emit(eventName: Events.collectionHealth, severity: .info, attributes: attrs)
            if let session = session, !self.healthReported, self.reportedSessions.contains(session.id) {
                let attributes = self.sessionAttributes(session)
                self.emit(eventName: Events.sessionUpdate, severity: .info, attributes: attributes)
                self.noteSessionEvent(session, attributes)
            }
            self.healthReported = true
            self.nextHealthDelayMs = min(self.nextHealthDelayMs * 2, maxHealthDelayMs)
        }
        healthTimer = work
        queue.asyncAfter(deadline: .now() + .milliseconds(nextHealthDelayMs), execute: work)
    }

    private func onSessionStart(_ session: SessionInfo, resumed: Bool) {
        // What an earlier session left behind is not this one's context.
        if !resumed { buffer.clear() }
        replay.budget.use(session.id)
        sessionImages = (session.id, control.settings.replayImages)
        nextHealthDelayMs = healthDelayMs
        healthReported = false
        triggers.resetSession()
        if let limits = store.get("triggerLimits")?.object, limits["sessionId"]?.string == session.id {
            triggers.restoreSessionLimits(limits["limits"])
        }
        restoreTriggerProgress(session.id)
        replay.onSessionStart()
        metricsSession.value = session.id
        currentSession.value = session.id
        if options.captureMetrics {
            memoryPeaks.settle(session.id)
            metrics.sessionStarted(session.id, resumed: resumed)
        }
        if control.settings.sessionsEnabled {
            reportedSessions.insert(session.id)
            let attributes = sessionAttributes(session)
            emit(
                eventName: resumed ? Events.sessionUpdate : Events.sessionStart,
                severity: .info,
                attributes: attributes,
                time: resumed ? nil : Clock.date(ms: session.startedAtMs)
            )
            noteSessionEvent(session, attributes)
        } else {
            // A resumed session still tracks activity for correlation. Its
            // newer timestamps must never close an old event on a later run.
            store.set(TracewayClient.sessionEventKey, nil)
        }
        updateCrashMetadata(session)
        runSessionChanged(session.id)
        applyReplay()
        scheduleRefresh()
    }

    private func onSessionEnd(_ session: SessionInfo, endedAtMs: Int64) {
        // Until the next activity starts its successor there is none.
        currentSession.value = nil
        metricsSession.value = nil
        updateCrashMetadata()
        runSessionChanged(nil)
        replay.onSessionEnd(session.id)
        if options.captureMetrics { memoryPeaks.ended(session.id) }
        emitSessionEnd(session, endedAtMs: endedAtMs)
    }

    /// The signal handler writes what is known now into a crash record.
    private func updateCrashMetadata(_ session: SessionInfo? = nil) {
        guard options.persistToDisk, started || session != nil, CrashReporter.recordsSignals else { return }
        var metadata = resourceAttributes
        for (key, value) in globalAttributes { metadata[key] = value }
        if let session = session ?? sessions?.current {
            metadata[Attr.sessionId] = session.id
            metadata[Attr.sessionStartedAt] = String(session.startedAtMs)
        }
        if let name = screen.name { metadata["app.screen.name"] = name }
        CrashReporter.updateMetadata(metadata, owner: ObjectIdentifier(self), appVersion: serviceVersion)
    }

    // MARK: - Taps and pointer triggers

    /// A tap the main thread described: a `browser.user_action.click` record
    /// naming the view, and a click for recording triggers. `matched` holds
    /// the click selectors of the triggers that the tapped view matched.
    func recordTap(target: TapTarget?, x: Double, y: Double, matched: Set<String>) {
        onQueue {
            guard !self.isShutdown, self.options.captureUserActions else { return }
            self.sessions?.markActivity()
            if let target = target, self.control.modeFor("userActions") != .off {
                var attrs: [String: AttributeValue] = [
                    "browser.css_selector": .string(target.selector),
                    "browser.tag_name": .string(target.tag),
                    "app.widget.name": .string(target.tag),
                    "app.screen.coordinate.x": .int(Int(saturating: x.rounded())),
                    "app.screen.coordinate.y": .int(Int(saturating: y.rounded())),
                ]
                if let id = target.id { attrs["app.widget.id"] = .string(id) }
                if let text = target.text { attrs["app.widget.text"] = .string(text) }
                if let label = target.label { attrs["app.widget.label"] = .string(label) }
                if let name = self.screen.name { attrs["app.screen.name"] = .string(name) }
                self.emit(eventName: Events.click, severity: .info, attributes: attrs)
            }
            if self.sequenceKinds.contains("click") {
                self.observePointer("click") { matched.contains($0) }
            }
        }
    }

    private func observePointer(_ type: String, _ test: @escaping (String) -> Bool) {
        guard control.enabled, sessions?.currentId != nil else { return }
        runFired(triggers.observe(ObservedEvent(
            timeMs: Clock.nowMs(),
            lookup: pageLookup([keyPointerAction: .string(type)]),
            sequence: type,
            targetMatches: test
        )))
    }

    /// The fields of an event the app reports itself, next to what every
    /// record can be matched on.
    private func pageLookup(_ fields: [String: JSON]) -> FieldLookup {
        return { [weak self] key in
            if let value = fields[key] { return value }
            guard let self = self else { return nil }
            if key.hasPrefix("global.") {
                return self.globalAttributes[String(key.dropFirst("global.".count))].map { .string($0) }
            }
            if key.hasPrefix("resource.") {
                return self.resourceAttributes[String(key.dropFirst("resource.".count))].map { .string($0) }
            }
            if key == Attr.sessionId { return self.sessions?.currentId.map { .string($0) } }
            return nil
        }
    }

    /// True for the SDK's own requests, which are not recorded as spans.
    /// Thread-safe: reads only constants.
    func isOwnRequest(_ url: String) -> Bool {
        endpoints?.isOwn(url) == true || routes.isOwn(url)
    }

    /// Whether a request to `url` carries a `traceparent` header.
    func propagatesTrace(to url: String) -> Bool {
        !isOwnRequest(url) && options.propagateTraceHeaderUrls.contains { TraceHeaderUrls.matches($0, url) }
    }

    // MARK: - Triggers

    private func runFired(_ fired: [FiredTrigger]) {
        for trigger in fired { runTrigger(trigger) }
        if !fired.isEmpty {
            store.set("triggerLimits", [
                "sessionId": JSON(sessions?.currentId),
                "limits": triggers.snapshotSessionLimits(),
            ])
        }
        saveTriggerProgress()
    }

    /// Keeps sequences under way across an app restart within the session.
    /// At most every two seconds: a step that counts frequent records changes
    /// progress on each of them.
    private func saveTriggerProgress(now: Bool = false) {
        guard triggers.progressVersion != savedProgressVersion else { return }
        let nowMs = Clock.nowMs()
        if !now, nowMs - lastProgressSaveMs < 2000 {
            if progressTimer == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.progressTimer = nil
                    self?.saveTriggerProgress(now: true)
                }
                progressTimer = work
                queue.asyncAfter(deadline: .now() + 2, execute: work)
            }
            return
        }
        progressTimer?.cancel()
        progressTimer = nil
        lastProgressSaveMs = nowMs
        savedProgressVersion = triggers.progressVersion
        let progress = triggers.snapshotProgress()
        let encoded = JSON.array([JSON(sessions?.currentId), progress]).encoded(sortedKeys: true)
        guard encoded != savedProgress else { return }
        savedProgress = encoded
        store.set("triggerProgress", ["sessionId": JSON(sessions?.currentId), "progress": progress])
    }

    private func restoreTriggerProgress(_ session: String?, only: Set<String>? = nil) {
        guard let session = session, let saved = store.get("triggerProgress")?.object,
              saved["sessionId"]?.string == session
        else { return }
        triggers.restoreProgress(saved["progress"], nowMs: nil, only: only)
    }

    private func runTrigger(_ fired: FiredTrigger) {
        let exceptionId = fired.cause.lookup("attributes.\(Attr.exceptionId)")?.string
        for (index, action) in fired.trigger.actions.enumerated() {
            runAction(action, exceptionId: exceptionId, triggerId: fired.trigger.id, actionIndex: index)
        }
        let wantsReplay = fired.trigger.actions.contains { $0.replay || $0.type == "startReplay" }
        var attrs: [String: AttributeValue] = ["traceway.trigger.id": .string(fired.trigger.id)]
        if let name = fired.trigger.name { attrs["traceway.trigger.name"] = .string(name) }
        // The server lists the sessions a recording trigger asked replay
        // for, with the sequence that did.
        if wantsReplay, control.replayMode != .off {
            attrs["traceway.trigger.replay"] = .string("true")
            attrs["traceway.trigger.steps"] = .string(fired.trigger.stepsJSON().encoded(sortedKeys: true))
        }
        emit(eventName: Events.triggerFired, severity: .info, attributes: attrs)
    }

    private static func selectorSet(_ signals: [String]?) -> Set<String>? {
        guard let signals = signals, !signals.contains("*") else { return nil }
        return Set(signals)
    }

    private func runAction(_ action: TriggerAction, exceptionId: String? = nil, triggerId: String? = nil,
                           actionIndex: Int = 0) {
        let now = Clock.nowMs()
        // A trigger that fires again extends the stream it started instead
        // of adding another one: a rule that matches frequent records would
        // otherwise pile up overrides for a day.
        let owner = triggerId.map { "trigger:\($0):\(actionIndex)" }
        switch action.type {
        case "flush":
            let lookbackMs = Int64((action.lookbackSeconds ?? 0) * 1000)
            router?.flushBuffered(sinceMs: now - lookbackMs, signals: TracewayClient.selectorSet(action.signals), untilMs: now)
            if action.replay, replay.flush(lookbackMs: lookbackMs, exceptionId: exceptionId) {
                replayFlushes += 1
            }
            // The file must not hold records that just left, or a crash
            // before the next save would send them again after a restart.
            if persisted != nil { persistBuffer() }
        case "stream":
            streamFor(action.signals ?? ["*"], replay: action.replay,
                      untilMs: now + Int64((action.durationSeconds ?? 0) * 1000), owner: owner, extend: true)
        case "startReplay":
            streamFor([], replay: true, untilMs: now + Int64((action.durationSeconds ?? 0) * 1000),
                      owner: owner, extend: true)
        case "emit":
            guard emitDepth < maxEmitDepth, let name = action.eventName else { break }
            var attrs: [String: AttributeValue] = [:]
            for (key, value) in action.attributes ?? [:] { attrs[key] = .string(value) }
            emit(eventName: name, severity: .info, attributes: attrs)
        case "capture":
            startLocalCapture(action, exceptionId: exceptionId, triggerId: triggerId ?? "local")
        default:
            break
        }
    }

    /// Sends the breadcrumbs recorded before this run began (restored from
    /// disk), as far back as the default exception trigger looks.
    private func flushEarlierRunBreadcrumbs() {
        guard let trigger = control.settings.triggers.first(where: { $0.id == defaultExceptionTriggerId }),
              trigger.enabled != false
        else { return }
        let now = Clock.nowMs()
        var flushed = 0
        for action in trigger.actions where action.type == "flush" && !action.replay {
            let lookbackMs = Int64((action.lookbackSeconds ?? 0) * 1000)
            flushed += router?.flushBuffered(
                sinceMs: now - lookbackMs, signals: TracewayClient.selectorSet(action.signals), untilMs: startedAtMs - 1
            ) ?? 0
        }
        // The file must not hold records that just left.
        if flushed > 0, persisted != nil { persistBuffer() }
    }

    private func persistBuffer(_ completion: (() -> Void)? = nil) {
        guard let persisted = persisted, control.settings.persist, !isShutdown else {
            completion?()
            return
        }
        persisted.save(sessionId: sessions?.currentId, entries: buffer.snapshot(), completion: completion)
    }

    private func streamFor(_ signals: [String], replay wantsReplay: Bool, untilMs: Int64,
                           capture: Bool = false, owner: String? = nil, extend: Bool = false) {
        let override = StreamOverride(signals: signals, untilMs: untilMs, replay: wantsReplay, includeOff: capture)
        if let owner = owner, extend {
            control.extendOverride(owner, override)
        } else if let owner = owner {
            control.setOverrides(owner, [override])
        } else {
            control.addOverride(override)
        }
        applyReplay()
        scheduleOverrideExpiry()
    }

    /// Re-applies replay when the next override ends, so a streaming
    /// capture returns to buffering on time.
    private func scheduleOverrideExpiry() {
        overrideTimer?.cancel()
        overrideTimer = nil
        guard let expiry = control.nextOverrideExpiryMs, !isShutdown else { return }
        let now = Clock.nowMs()
        let remaining = expiry > now ? expiry - now : 0
        // Cap to one day to prevent Int64 + 1 and DispatchTimeInterval nanosecond overflow;
        // when the timer fires early for a multi-day capture, it reschedules until expiry.
        let delay = min(remaining, 86_400_000) + 1
        let work = DispatchWorkItem { [weak self] in
            self?.overrideTimer = nil
            self?.applyReplay()
            self?.scheduleOverrideExpiry()
        }
        overrideTimer = work
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(delay)), execute: work)
    }

    func applyReplay() {
        let session = sessions?.currentId
        let settings = control.settings
        replay.applyPrivacy(maskAllInputs: settings.replayMaskAllInputs, images: settings.replayImages)
        replay.apply(
            control.replayMode,
            maxAgeMs: Int64(settings.bufferMaxAgeSeconds * 1000),
            sessionSampled: control.hasReplayOverride
                || (session.map { Ids.unitHash($0) < settings.replaySessionSampleRate } ?? false)
        )
    }

    /// Attaches the screen recorder replay clips come from.
    func attachReplaySource(_ source: ReplaySource?) {
        onQueue {
            self.screenRecorder = source
            self.replay.attach(source)
            self.applyReplay()
        }
    }

    // MARK: - Captures

    private func readLocalCaptures() -> [[String: JSON]] {
        let now = Clock.nowMs()
        return (store.get("localCaptures")?.array ?? []).compactMap { item in
            guard let capture = item.object, capture["id"]?.string != nil, capture["triggerId"]?.string != nil,
                  let until = capture["untilMs"]?.int, Int64(until) > now
            else { return nil }
            return capture
        }
    }

    /// The trigger and end of a capture `readLocalCaptures` returned.
    private static func localCapture(_ capture: [String: JSON]) -> (triggerId: String, untilMs: Int64)? {
        guard let triggerId = capture["triggerId"]?.string, let until = capture["untilMs"]?.int else { return nil }
        return (triggerId, Int64(until))
    }

    /// Local captures outlive the app run that started them, like the
    /// browser SDK's outlive a page: a restart keeps streaming until they end.
    private func restoreLocalCaptures() {
        for capture in readLocalCaptures() {
            guard let local = TracewayClient.localCapture(capture) else { continue }
            let signals = capture["signals"]?.array?.compactMap { $0.string } ?? ["*"]
            control.setOverrides("local:\(local.triggerId)", [
                StreamOverride(
                    signals: signals,
                    untilMs: local.untilMs,
                    replay: capture["replay"]?.bool == true,
                    includeOff: true
                ),
            ])
        }
    }

    /// A capture a trigger started on this device: upload the lookback
    /// once, then stream the selected signals until it ends. While it runs,
    /// the same trigger only extends it.
    private func startLocalCapture(_ action: TriggerAction, exceptionId: String?, triggerId: String) {
        let now = Clock.nowMs()
        var untilMs = now + Int64((action.durationSeconds ?? 0) * 1000)
        let signals = action.signals ?? ["*"]
        var captures = readLocalCaptures()
        if let index = captures.firstIndex(where: { $0["triggerId"]?.string == triggerId }) {
            untilMs = max(Int64(captures[index]["untilMs"]?.int ?? 0), untilMs)
            captures[index]["untilMs"] = JSON(untilMs)
        } else {
            let id = "\(triggerId):\(now)"
            captures.append([
                "id": .string(id),
                "triggerId": .string(triggerId),
                "untilMs": JSON(untilMs),
                "signals": JSON(signals),
                "replay": .bool(action.replay),
            ])
            runAction(
                TriggerAction(type: "flush", lookbackSeconds: action.lookbackSeconds ?? 60,
                              signals: signals, replay: action.replay),
                exceptionId: exceptionId
            )
            emit(eventName: Events.captureStarted, severity: .info, attributes: [
                "traceway.capture.id": .string(id),
                "traceway.capture.source": .string("trigger"),
                "traceway.trigger.id": .string(triggerId),
                "traceway.capture.until": .string(ISO8601.format(millis: untilMs)),
            ])
        }
        store.set("localCaptures", .array(captures.map { .object($0) }))
        streamFor(signals, replay: action.replay, untilMs: untilMs, capture: true, owner: "local:\(triggerId)")
    }

    private func confirmCaptures() {
        guard !capturesConfirmed, !isShutdown else { return }
        capturesConfirmed = true
        runCaptures(control.settings)
        applyReplay()
    }

    /// Starts the dashboard's captures aimed at this app. The lookback flush
    /// runs once per capture, remembered across app starts; streaming lasts
    /// until the capture's end.
    private func runCaptures(_ settings: Settings) {
        guard started else { return }
        let now = Date()
        let nowMs = Clock.ms(now)
        control.setOverrides("remote-captures", settings.captures.filter { $0.until > now }.map {
            StreamOverride(signals: $0.signals ?? ["*"], untilMs: Clock.ms($0.until),
                           replay: $0.replay, includeOff: true)
        })
        scheduleOverrideExpiry()
        guard capturesConfirmed else { return }
        let stored = store.get("captures")?.array ?? []
        var done: [[String: JSON]] = stored.compactMap { item in
            guard let capture = item.object, let id = capture["id"], id.string != nil,
                  let untilMs = capture["untilMs"], let until = untilMs.int, Int64(until) > nowMs
            else { return nil }
            return ["id": id, "untilMs": untilMs]
        }
        var changed = done.count != stored.count
        for capture in settings.captures where capture.until > now {
            if done.contains(where: { $0["id"]?.string == capture.id }) { continue }
            let lookbackSeconds = capture.lookbackSeconds ?? 600
            if lookbackSeconds > 0 {
                runAction(TriggerAction(type: "flush", lookbackSeconds: lookbackSeconds,
                                        signals: capture.signals ?? ["*"], replay: capture.replay))
            }
            emit(eventName: Events.captureStarted, severity: .info, attributes: [
                "traceway.capture.id": .string(capture.id),
                "traceway.capture.source": .string("remote"),
            ])
            done.append(["id": .string(capture.id), "untilMs": JSON(Clock.ms(capture.until))])
            changed = true
        }
        if changed { store.set("captures", .array(done.map { .object($0) })) }
    }

    private func onSettingsChanged(_ settings: Settings) {
        let console = options.captureLogs && control.modeFor("console") != .off
        // Set before the signal reads as on: the first read after skips.
        if console, !consoleCaptured.value, readsOSLog.value { consoleResumedAt.value = Date() }
        consoleCaptured.value = console
        runCaptures(settings)
        buffer.retain { control.canExport($0.signal) }
        if !settings.persist { persisted?.clear() }
        buffer.configure(maxBytes: settings.bufferMaxBytes, maxAgeMs: Int64(settings.bufferMaxAgeSeconds * 1000))
        // Triggers that were already running keep their progress: what was
        // saved can be up to two seconds older, and would undo a fire.
        restoreTriggerProgress(sessions?.currentId, only: triggers.setTriggers(settings.triggers))
        var kinds: Set<String> = []
        var clickSelectors: [String] = []
        for trigger in triggers.triggers {
            for step in trigger.steps {
                kinds.formUnion(eventKinds(step.match))
                collectSelectors(step.match, type: "click", into: &clickSelectors)
            }
        }
        sequenceKinds = kinds
        interaction.update(
            recordTaps: options.captureUserActions && control.modeFor("userActions") != .off,
            clickSelectors: options.captureUserActions ? clickSelectors : []
        )
        observeScreenForSequences()
        applyReplay()
        metrics.configure(settings.activeMetrics, flushSeconds: settings.metrics.flushSeconds)
    }

    private func collectSelectors(_ matcher: Matcher, type: String, into out: inout [String]) {
        switch matcher {
        case .event(let event): if event.type == type, !out.contains(event.value) { out.append(event.value) }
        case .all(let items), .any(let items): for item in items { collectSelectors(item, type: type, into: &out) }
        case .not(let inner): collectSelectors(inner, type: type, into: &out)
        case .condition: break
        }
    }

    /// Triggers that arrive after the app reached its current screen still
    /// see that screen once, as the browser SDK lets them see the page it
    /// loaded.
    private func observeScreenForSequences() {
        guard !screenObservedForSequences, let screen = currentScreen, sequenceKinds.contains("navigation"),
              control.enabled, sessions?.currentId != nil, options.captureNavigation
        else { return }
        screenObservedForSequences = true
        runFired(triggers.observe(ObservedEvent(
            timeMs: Clock.nowMs(),
            lookup: pageLookup([
                "event.name": .string(Events.navigation),
                "signal": "navigation",
                "attributes.url.full": .string(screen),
            ])
        )))
    }

    // MARK: - OpAMP

    private func describe() -> AgentDescription {
        var nonIdentifying: [String: JSON] = [:]
        for (key, value) in resourceAttributes where key != "service.name" && key != "service.instance.id" {
            nonIdentifying[key] = .string(TracewayClient.clip(value))
        }
        for (key, value) in globalAttributes where key.utf8.count <= 128 {
            nonIdentifying[key] = .string(TracewayClient.clip(value))
        }
        if let session = sessions?.currentId { nonIdentifying[Attr.sessionId] = .string(session) }
        return AgentDescription(
            identifying: [
                "service.name": .string(serviceName),
                "service.instance.id": .string(Ids.uuidString(instanceUid)),
            ],
            nonIdentifying: OpampAttributes(nonIdentifying)
        )
    }

    /// At most the 1024 UTF-8 bytes the server reads of a value.
    static func clip(_ value: String) -> String {
        guard value.utf8.count > 1024 else { return value }
        var out = ""
        var bytes = 0
        for scalar in value.unicodeScalars {
            bytes += String(scalar).utf8.count
            if bytes > 1024 { break }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    private func applyRemoteConfig(_ config: RemoteConfig) -> ApplyResult {
        let body = config.configMap["traceway"].map { String(decoding: $0.body, as: UTF8.self) } ?? "{}"
        let overlay: [String: JSON]
        do {
            overlay = try parseSettingsDocument(body)
        } catch {
            return .failed("\(error)")
        }
        control.applyRemote(overlay)
        let hash = Ids.hex(config.configHash)
        store.set("config", ["hash": .string(hash), "body": .string(body)])
        emit(eventName: Events.configApplied, severity: .info, attributes: ["traceway.config.hash": .string(hash)])
        Log.debug("remote config applied (\(hash))")
        return .applied
    }

    /// The polls a change may ask for in `refreshWindowMs`; further changes
    /// wait until the oldest of them is that old.
    static let refreshesPerWindow = 2
    static let refreshWindowMs: Int64 = 60_000

    /// How long a change waits for its poll at `nowMs`, given when the
    /// polls of the last `refreshWindowMs` were made (oldest first): 2 s,
    /// or until the oldest of `refreshesPerWindow` of them is a window old.
    static func refreshDelayMs(nowMs: Int64, recent: [Int64]) -> Int64 {
        let inWindow = recent.filter { nowMs - $0 < refreshWindowMs }
        guard inWindow.count >= refreshesPerWindow else { return 2000 }
        let oldest = inWindow[inWindow.count - refreshesPerWindow]
        return max(2000, Int64.saturatingSum(oldest, refreshWindowMs) - nowMs)
    }

    /// A targeting attribute or the session changed: let the server
    /// re-evaluate its rules soon (2 s later), without a poll per change,
    /// and at most `refreshesPerWindow` times a minute: an attribute that
    /// changes all the time must not become a poll every 2 s.
    private func scheduleRefresh() {
        guard opamp != nil, refreshTimer == nil else { return }
        let now = AppVitals.monotonicMs()
        refreshTimes.removeAll { now - $0 >= TracewayClient.refreshWindowMs }
        let delayMs = TracewayClient.refreshDelayMs(nowMs: now, recent: refreshTimes)
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.refreshTimer = nil
            self.refreshTimes.append(AppVitals.monotonicMs())
            self.opamp?.refresh()
        }
        refreshTimer = work
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(delayMs)), execute: work)
    }

    // MARK: - Testing

    var isTesting: Bool { overrides != nil }
    var testReplaySource: ReplaySource? { overrides?.replaySource }

    /// Stops the client the way the system kills an app: nothing more is
    /// saved or sent.
    func killForTesting() {
        queue.sync {
            isShutdown = true
            // A write still scheduled (`StateStore` writes 250 ms after a
            // change) would not happen in a killed process either.
            store.seal()
            opamp?.stop()
            replay.stop()
            metrics.stop()
            vitals?.stop()
        }
        TracewayClient.sharedLock.lock()
        if TracewayClient._shared === self { TracewayClient._shared = nil }
        TracewayClient.sharedLock.unlock()
    }

    static func resetForTesting() {
        let client = installed
        client?.shutdown()
        // A test leaves nothing of its client behind, wherever it runs.
        client?.awaitStopped(timeout: 10)
        sharedLock.lock()
        _shared = nil
        _everStarted = false
        sharedLock.unlock()
        Log.resetForTesting()
    }
}

// MARK: - Exit reasons, app hangs and log capture

extension TracewayClient {
    // MARK: Exit reasons

    /// Notes a crash or fatal hang the SDK recorded itself, so MetricKit's
    /// report of the same one is not sent again. On the client's queue.
    func recordExit(_ entry: ExitLedgerEntry) {
        let ledger = ExitReasons.ledger(store.get(ExitReasons.ledgerKey))
        let updated = ExitReasons.appending(entry, to: ledger, nowMs: Clock.nowMs())
        store.set(ExitReasons.ledgerKey, .array(updated.map { $0.encoded() }))
    }

    /// Writes this run's record for the next run, and decides whether the
    /// last run most likely ran out of memory: then `app.oom` is counted,
    /// unless MetricKit reports a crash within `ExitReasons.oomGraceMs`.
    private func checkLastRunExit(_ stateDir: URL?, crashRecorded: Bool) {
        guard options.captureExitReasons, stateDir != nil else { return }
        let previous = RunRecord.decode(store.get(ExitReasons.runKey))
        let exited = ExitMarker.take(directory: stateDir)
        let current = RunRecord(
            startedAtMs: Clock.nowMs(),
            appVersion: serviceVersion,
            appBuild: ExitReasons.appBuild,
            osVersion: resourceAttributes["os.version"] ?? "",
            bootTimeSec: ExitReasons.bootTimeSec(),
            foreground: false,
            debugger: AppVitals.debuggerAttached(),
            sessionId: sessions?.currentId
        )
        previousRun = previous
        runRecord = current
        store.set(ExitReasons.runKey, current.encoded())
        guard let last = previous, options.captureMetrics else { return }
        let ledger = ExitReasons.ledger(store.get(ExitReasons.ledgerKey))
        let uncaught = ledger.contains { $0.kind == .exception && $0.ms >= last.startedAtMs }
        guard ExitReasons.likelyOutOfMemory(previous: last, current: current, exited: exited,
                                            crashRecorded: crashRecorded || uncaught)
        else { return }
        let work = DispatchWorkItem { [weak self] in self?.commitPendingOOM() }
        pendingOOM = work
        let grace = min(max(overrides?.exitReasonGraceMs ?? ExitReasons.oomGraceMs, 0), 600_000)
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(grace)), execute: work)
    }

    /// Counts the likely out-of-memory exit now. On the client's queue.
    private func commitPendingOOM() {
        guard let pending = pendingOOM else { return }
        pending.cancel()
        pendingOOM = nil
        guard !isShutdown else { return }
        metrics.oom()
    }

    /// Changes this run's record; a debugger attached since is noted. On
    /// the client's queue.
    private func updateRun(_ change: (inout RunRecord) -> Void) {
        guard var record = runRecord else { return }
        change(&record)
        if !record.debugger, AppVitals.debuggerAttached() { record.debugger = true }
        guard record != runRecord else { return }
        runRecord = record
        store.set(ExitReasons.runKey, record.encoded())
    }

    /// The app is in the foreground now (`true`) or not; any thread.
    func runForeground(_ foreground: Bool) {
        onQueue { self.updateRun { $0.foreground = foreground } }
    }

    /// The system told the app it terminates (`willTerminate`): not an
    /// abnormal exit. Any thread; saved by the flush that follows.
    func appTerminating() {
        onQueue { self.updateRun { $0.terminated = true } }
    }

    private func runSessionChanged(_ session: String?) {
        updateRun { $0.sessionId = session }
    }

    private func runShutDown() {
        updateRun { $0.shutdown = true }
    }

    /// Commits a likely out-of-memory exit before the app may be killed in
    /// the background. On the client's queue.
    private func settlePendingExit() {
        if pendingOOM != nil { commitPendingOOM() }
    }

    // MARK: MetricKit

    /// A MetricKit diagnostic payload (`jsonRepresentation()`), with its
    /// window when the caller has it: its crashes the SDK did not record
    /// itself become issues (`app.crash`), its watchdog terminations
    /// `WatchdogTermination` issues (`app.anr`). Any thread.
    func receiveDiagnosticPayload(_ data: Data, begin: Date?, end: Date?) {
        onQueue { [weak self] in self?.handleDiagnosticPayload(data, begin: begin, end: end) }
    }

    private func handleDiagnosticPayload(_ data: Data, begin: Date?, end: Date?) {
        guard !isShutdown, options.captureExitReasons else { return }
        let crashes = MetricKitDiagnostics.parseCrashes(data, begin: begin, end: end)
        guard !crashes.isEmpty else { return }
        // The last run crashed: it did not run out of memory.
        pendingOOM?.cancel()
        pendingOOM = nil
        let ledger = ExitReasons.ledger(store.get(ExitReasons.ledgerKey))
        for crash in crashes {
            if crash.isWatchdogTermination {
                if options.captureMetrics { metrics.anr() }
                // The hang it ended was reported already, with its stack.
                if ExitReasons.fatalHangReported(crash, ledger: ledger) { continue }
            } else {
                if ExitReasons.recordedInProcess(crash, ledger: ledger) { continue }
                if options.captureMetrics { metrics.crash() }
            }
            emitMetricKitCrash(crash)
        }
    }

    /// A crash or watchdog termination MetricKit saw, under the resource of
    /// the run it ended, with that run's session when it was the last one.
    private func emitMetricKitCrash(_ crash: MetricKitCrash) {
        var resource = resourceAttributes
        if let version = crash.appVersion { resource["service.version"] = version }
        if let os = crash.osVersion.flatMap(MetricKitDiagnostics.osVersionNumber) {
            resource["os.version"] = os
            if let major = os.split(separator: ".").first { resource["os.major"] = String(major) }
        }
        if let device = crash.deviceType { resource["device.model"] = device }
        var attrs: [String: AttributeValue] = [
            "exception.type": .string(crash.issueType),
            "exception.stacktrace": .string(crash.stackTrace),
            "exception.escaped": .bool(true),
            "traceway.exit.source": .string("metrickit"),
            Attr.exceptionId: .string(Ids.uuidv4()),
        ]
        if !crash.isWatchdogTermination { attrs["traceway.crash"] = .bool(true) }
        attrs["exception.message"] = .string(crash.issueMessage)
        if let reason = crash.terminationReason { attrs["traceway.exit.reason"] = .string(reason) }
        if let type = crash.exceptionType {
            attrs["traceway.exit.mach_exception"] = .string(MetricKitDiagnostics.machExceptionName(type))
        }
        if let signal = crash.signal { attrs["traceway.exit.signal"] = .int(signal) }
        let beginMs = millisecondsSaturating(crash.begin.timeIntervalSince1970)
        if let last = previousRun, let session = last.sessionId,
           beginMs >= Int64.saturatingSum(last.startedAtMs, -60_000) {
            attrs[Attr.sessionId] = .string(session)
        }
        let atMs = min(millisecondsSaturating(crash.end.timeIntervalSince1970), Clock.nowMs())
        emitEarlierRun(eventName: Events.exception, severity: .fatal, attributes: attrs, resource: resource,
                       time: Clock.date(ms: atMs))
    }

    // MARK: App hangs

    /// The hang a process that died during it left on disk, reported with
    /// `app.hang.fatal = true` under that run's resource. Whether there was
    /// one. On the client's queue.
    private func reportFatalHang(_ stateDir: URL?) -> Bool {
        guard let hang = AppHangMonitor.takeFatal(directory: stateDir) else { return false }
        recordExit(ExitLedgerEntry(kind: .hang, signal: 0, ms: Int64.saturatingSum(hang.startedAtMs, hang.blockedMs)))
        guard options.captureAppHangs, let attrs = acceptedHangAttributes(hang) else { return true }
        var resource = resourceAttributes
        for (key, value) in hang.resource { resource[key] = value }
        emitEarlierRun(eventName: Events.exception, severity: .fatal, attributes: attrs,
                       resource: resource, time: Clock.date(ms: hang.startedAtMs))
        return true
    }

    /// A hang that ended, from the hang monitor's queue: an `AppHang` issue
    /// with the main thread's stack, unless `ignoreErrors` or
    /// `beforeCapture` says otherwise.
    func reportAppHang(_ hang: AppHangReport) {
        guard !isShutdown, !hang.fatal, let attrs = acceptedHangAttributes(hang) else { return }
        let time = Clock.date(ms: hang.startedAtMs)
        afterLogs { self.emit(eventName: Events.exception, severity: .error, attributes: attrs, time: time) }
    }

    private func acceptedHangAttributes(_ hang: AppHangReport) -> [String: AttributeValue]? {
        let message = hang.message
        guard !ignored(type: AppHangReport.type, message: message) else { return nil }
        let attrs = appHangAttributes(hang)
        guard reports(TracewayCapturedError(
            error: nil, type: AppHangReport.type, message: message, isMessage: false,
            attributes: TracewayClient.strings(attrs), stackTrace: hang.stackTrace
        )) else { return nil }
        return attrs
    }

    private func appHangAttributes(_ hang: AppHangReport) -> [String: AttributeValue] {
        var attrs: [String: AttributeValue] = [:]
        for (key, value) in hang.attributes { attrs[key] = .string(value) }
        if let ms = hang.attributes["app.screen.duration_ms"].flatMap({ Int($0) }) {
            attrs["app.screen.duration_ms"] = .int(ms)
        }
        attrs["exception.type"] = .string(AppHangReport.type)
        attrs["exception.message"] = .string(hang.message)
        attrs["exception.stacktrace"] = .string(hang.stackTrace)
        attrs["app.hang.duration_ms"] = .int(Int(clamping: hang.blockedMs))
        attrs["app.hang.fatal"] = .bool(hang.fatal)
        attrs[Attr.exceptionId] = .string(Ids.uuidv4())
        return attrs
    }

    // MARK: Log capture

    /// Read unified-log entries periodically, before an exception and on
    /// backgrounding. A stream gets one early poll for its startup logs.
    func startLogCapture(_ reader: OSLogReader) {
        readsOSLog.value = true
        logQueue.async { [weak self] in
            guard let self = self else { return }
            self.osLog = reader
            self.scheduleLogPoll(first: true)
        }
    }

    /// On `logQueue`.
    private func scheduleLogPoll(first: Bool = false) {
        logTimer?.cancel()
        logTimer = nil
        guard !isShutdown, osLog != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pollLogs()
            self?.scheduleLogPoll()
        }
        logTimer = work
        let delay = options.logPollDelayMs(first: first)
        logQueue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
    }

    /// Hands the lines logged since the last read to the client's queue. On
    /// `logQueue`.
    private func pollLogs() {
        guard let reader = osLog, !isShutdown, consoleCaptured.value else { return }
        let lines = readLogs(reader)
        guard !lines.isEmpty else { return }
        onQueue { self.emitLogLines(lines) }
    }

    /// The lines logged since the last read, without those logged while the
    /// console signal was off. On `logQueue`.
    private func readLogs(_ reader: OSLogReader) -> [CapturedLogLine] {
        let resumedAt: Date? = consoleResumedAt.withValue { at in
            defer { at = nil }
            return at
        }
        if let resumedAt = resumedAt { reader.skip(to: resumedAt) }
        return reader.read()
    }

    /// On the client's queue.
    private func emitLogLines(_ lines: [CapturedLogLine]) {
        for line in lines {
            var attrs: [String: AttributeValue] = ["log.source": .string("oslog")]
            if !line.subsystem.isEmpty { attrs["oslog.subsystem"] = .string(line.subsystem) }
            if !line.category.isEmpty { attrs["oslog.category"] = .string(line.category) }
            emit(eventName: nil, severity: line.level.severity, body: line.message, attributes: attrs, time: line.date)
        }
    }

    /// Exceptions must get to disk promptly. A background flush has a
    /// UIKit task to keep the process alive while it reads the log. Ending
    /// that task early can suspend the app before the lines are exported.
    /// Both share a read, with a separate deadline for each kind of work.
    private func afterLogs(for purpose: LogWaiters.Purpose = .exception, _ work: @escaping () -> Void) {
        guard readsOSLog.value else {
            onQueue(work)
            return
        }
        let ticket = waitingForLogs.withValue { waiting in
            waiting.enqueue(Unchecked(work), for: purpose)
        }
        if ticket.firstForPurpose {
            queue.asyncAfter(deadline: .now() + purpose.timeout) { [weak self] in
                self?.releaseLogWaiters(ticket.read, for: purpose)
            }
        }
        guard ticket.startRead else { return }
        logQueue.async { [weak self] in
            guard let self = self else { return }
            self.pollLogs()
            self.releaseLogWaiters(ticket.read)
        }
    }

    /// Hand work to the client's queue once, on completion or timeout.
    private func releaseLogWaiters(_ read: Int, for purpose: LogWaiters.Purpose? = nil) {
        let jobs = waitingForLogs.withValue { waiting in
            waiting.read == read ? waiting.take(purpose) : []
        }
        for job in jobs { onQueue(job.value) }
    }

    /// Run all remaining work immediately on the client's queue at shutdown.
    private func runLogWaiters() {
        let jobs = waitingForLogs.withValue { $0.take() }
        for job in jobs { job.value() }
    }

    /// The lines logged so far, read within `timeout` seconds (a crash is
    /// on its way).
    private func readLogsNow(timeout: TimeInterval) -> [CapturedLogLine] {
        guard readsOSLog.value, consoleCaptured.value else { return [] }
        let box = Locked<[CapturedLogLine]>([])
        let done = DispatchSemaphore(value: 0)
        logQueue.async { [weak self] in
            if let self = self, let reader = self.osLog { box.value = self.readLogs(reader) }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return [] }
        return box.value
    }

    /// Waits up to `timeout` seconds for log reads already queued, so a
    /// flush sends what they found.
    private func awaitLogReads(timeout: TimeInterval) {
        guard readsOSLog.value else { return }
        let drained = DispatchSemaphore(value: 0)
        logQueue.async { drained.signal() }
        _ = drained.wait(timeout: .now() + timeout)
    }

    private func stopLogCapture() {
        logQueue.async { [weak self] in
            self?.logTimer?.cancel()
            self?.logTimer = nil
        }
    }

    /// Lines the app wrote to standard output or error (`captureStdout`),
    /// as console lines with `log.source` `stdout` / `stderr`. The SDK's own
    /// lines are left out, and `NSLog`'s copy on standard error while the
    /// unified log is read. Any thread.
    func recordStdLines(_ lines: [String], stream: String) {
        guard options.captureStdout, !isStopping, !isShutdown, consoleCaptured.value else { return }
        let skipNSLog = stream == "stderr" && readsOSLog.value
        let kept = lines.filter { !OSLogReader.isOwnLine($0) && !(skipNSLog && TracewayClient.isNSLogLine($0)) }
        guard !kept.isEmpty else { return }
        let now = Date()
        let severity: Severity = stream == "stderr" ? .error : .info
        onQueue {
            for line in kept {
                self.emit(eventName: nil, severity: severity, body: OSLogReader.clip(line),
                          attributes: ["log.source": .string(stream)], time: now)
            }
        }
    }

    private static let nsLogLine = try? NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+[+-]\d{4} [^\[\]]+\[\d+:[0-9a-fA-F]+\] "#
    )

    /// `2024-05-01 10:00:00.123456+0200 MyApp[1234:56789] text`: what
    /// `NSLog` writes to standard error besides the unified log.
    static func isNSLogLine(_ line: String) -> Bool {
        nsLogLine?.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)) != nil
    }
}

// MARK: - RouterHooks

extension TracewayClient: RouterHooks {
    var sessionId: String? { sessions?.currentId }

    func globalAttribute(_ key: String) -> String? { globalAttributes[key] }

    // Only session events carry traceway.session.started_at, as in the browser SDK: the server reads the
    // session's start from them and nothing else.
    func enrichLog(_ record: inout ReadableLogRecord, signal: String) -> Bool {
        let existing = record.attributes
        // The user signed in now may not be the one who left this record.
        if existing[Attr.previousRun] == .bool(true) { return true }
        for (key, value) in globalAttributes where existing[key] == nil {
            record.setAttribute(key: key, value: .string(value))
        }
        // A crash is never collapsed into other errors or held to their rate.
        if signal == "errors", existing["traceway.crash"] != .bool(true) {
            let key = "\(existing["exception.type"]?.description ?? ""):\(existing["exception.message"]?.description ?? "")"
            guard admitError(key) else {
                suppressedErrorsTotal += 1
                scheduleHealth()
                return false
            }
            if suppressedErrors > 0 {
                record.setAttribute(key: "traceway.error.suppressed_count", value: .int(suppressedErrors))
                suppressedErrors = 0
            }
        }
        return true
    }

    /// Stops a crash loop from flooding the server: identical errors within
    /// a second collapse into one, and no more than 60 leave per minute.
    /// Uses a monotonic clock so backward wall-clock jumps cannot suppress
    /// subsequent errors.
    func admitError(_ key: String, nowMs: Int64 = AppVitals.monotonicMs()) -> Bool {
        if key == lastErrorKey, nowMs >= lastErrorMs, nowMs - lastErrorMs < duplicateErrorWindowMs {
            suppressedErrors += 1
            Log.debug("dropped \(shortened(key)): the same error within a second")
            return false
        }
        errorTimes.removeAll { nowMs < $0 || nowMs - $0 > 60_000 }
        if errorTimes.count >= maxErrorsPerMinute {
            suppressedErrors += 1
            Log.debug("dropped \(shortened(key)): suppressed (more than \(maxErrorsPerMinute) errors a minute)")
            return false
        }
        errorTimes.append(nowMs)
        lastErrorKey = key
        lastErrorMs = nowMs
        return true
    }

    func observe(_ observed: ObservedRecord) {
        guard observed.signal != signalControl, control.enabled else { return }
        // An error or message left out by its sample rate is as if it never
        // happened: it must not upload breadcrumbs or a clip of its own.
        if observed.routed == .filtered, observed.signal == "errors" || observed.signal == "messages" { return }
        if observed.item.attributes[Attr.previousRun] == .bool(true) {
            // An issue of an earlier run: no trigger of this run fires for
            // it, and neither this run's breadcrumbs nor its screen are its
            // context. The breadcrumbs earlier runs left in the buffer are.
            observed.item.setAttribute(Attr.replayStatus, .string("buffer_unavailable"))
            flushEarlierRunBreadcrumbs()
            flushSoon()
            return
        }
        if observed.signal == "navigation", sequenceKinds.contains("navigation") {
            screenObservedForSequences = true
        }
        let fired = triggers.observe(ObservedEvent(timeMs: observed.timeMs, lookup: observed.lookup))
        let item = observed.item
        var isError = false
        if observed.signal == "errors", case .log = item.record { isError = true }

        var flushRequested = false
        var replayAvailable = false
        if isError {
            replayAvailable = control.replayMode != .off
            let defaultTrigger = control.settings.triggers.first { $0.id == defaultExceptionTriggerId }
            let replayRequested = fired.contains { $0.trigger.actions.contains { $0.replay || $0.type == "startReplay" } }
            flushRequested = fired.contains {
                $0.trigger.actions.contains { $0.replay && ($0.type == "flush" || $0.type == "capture") }
            }
            let skipped = triggers.skipped[defaultExceptionTriggerId]
            let status: String
            if control.replayMode == .off {
                status = "disabled"
            } else if replayRequested {
                status = "requested"
            } else if let skipped = skipped {
                status = skipped
            } else {
                status = defaultTrigger?.enabled == false ? "trigger_disabled" : "not_triggered"
            }
            item.setAttribute(Attr.replayStatus, .string(status))
            // A clip skipped for cooldown or the per-session limit still gets
            // its breadcrumbs: only the replay is rationed.
            let contextActions = (defaultTrigger?.actions ?? []).filter { $0.type == "flush" && !$0.replay }
            if skipped == "cooldown" || skipped == "session_clip_limit" {
                for action in contextActions { runAction(action) }
            }
            let lookback = contextActions.map { $0.lookbackSeconds ?? 0 }.max() ?? 0
            item.setAttribute("traceway.context.lookback_seconds", .double(lookback))
            item.setAttribute("traceway.context.evicted", .int(buffer.evictedCount))
        }

        let flushesBefore = replayFlushes
        runFired(fired)
        if isError, replayAvailable, flushRequested, replayFlushes == flushesBefore {
            item.setAttribute(Attr.replayStatus, .string("buffer_unavailable"))
        }
        if !fired.isEmpty { router?.sendIfStreaming(observed) }
        if observed.signal == "errors" || observed.signal == "messages" { flushSoon() }
    }
}

/// The `afterLogs` work waiting for one unified-log read.
private struct LogWaiters {
    enum Purpose {
        case exception, background

        var timeout: TimeInterval {
            switch self {
            case .exception: return 0.5
            case .background: return 3
            }
        }
    }

    typealias Job = Unchecked<() -> Void>
    private var jobs: [Purpose: [Job]] = [:]
    private(set) var read = 0
    private var reading = false

    mutating func enqueue(_ job: Job, for purpose: Purpose) -> (read: Int, startRead: Bool, firstForPurpose: Bool) {
        // A deadline can release every waiter while OSLogStore is still
        // blocked. New work shares that read and gets its own deadline.
        let start = !reading
        if start {
            reading = true
            read += 1
        }
        let first = jobs[purpose] == nil
        jobs[purpose, default: []].append(job)
        return (read, start, first)
    }

    mutating func take(_ purpose: Purpose? = nil) -> [Job] {
        if let purpose = purpose { return jobs.removeValue(forKey: purpose) ?? [] }
        reading = false
        // Record pending errors before the background flush starts.
        defer { jobs.removeAll() }
        return (jobs[.exception] ?? []) + (jobs[.background] ?? [])
    }
}

/// Hands a value the SDK synchronizes itself to another queue.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// What the main thread reads to record taps: whether taps are recorded and
/// which click selectors the triggers name. Updated on the client's queue.
final class InteractionState {
    private let lock = NSLock()
    private var _recordTaps = false
    private var _clickSelectors: [String] = []

    func update(recordTaps: Bool, clickSelectors: [String]) {
        lock.lock()
        _recordTaps = recordTaps
        _clickSelectors = clickSelectors
        lock.unlock()
    }

    var snapshot: (recordTaps: Bool, clickSelectors: [String]) {
        lock.lock(); defer { lock.unlock() }
        return (_recordTaps, _clickSelectors)
    }
}

extension TracewayLogLevel {
    var severity: Severity {
        switch self {
        case .trace: return .trace
        case .debug: return .debug
        case .info: return .info
        case .warn: return .warn
        case .error: return .error
        case .fatal: return .fatal
        }
    }
}
