import AVFAudio
import Foundation
import os
import UIKit
import WebKit

/// Deterministic watchdog & timeout policy shared between `WebViewAudioCapture` and unit tests.
struct AudioCaptureWatchdogPolicy: Equatable, Sendable {
    static let swiftHeartbeatInterval: TimeInterval = 1.0
    static let jsWatchdogCheckIntervalMs: Int = 500
    static let jsDeadManTimeoutMs: Int = 3_000
    static let wallClockJumpThreshold: TimeInterval = 1.5
    static let builtInMicHandshakeTimeout: TimeInterval = 3.0
    static let bluetoothHandshakeTimeout: TimeInterval = 8.0

    static func handshakeTimeout(isBluetoothRoute: Bool) -> TimeInterval {
        isBluetoothRoute ? bluetoothHandshakeTimeout : builtInMicHandshakeTimeout
    }

    static func shouldTriggerDeadManStop(lastHeartbeatMs: Int64, nowMs: Int64) -> Bool {
        (nowMs - lastHeartbeatMs) > Int64(jsDeadManTimeoutMs)
    }

    static func detectedWallClockJump(
        expectedDelta: TimeInterval,
        actualWallDelta: TimeInterval,
    ) -> Bool {
        abs(actualWallDelta - expectedDelta) > wallClockJumpThreshold
    }

    static func isBluetoothAudioRouteActive() -> Bool {
        let route = AVAudioSession.sharedInstance().currentRoute
        let bluetoothPorts: Set<AVAudioSession.Port> = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE]
        return route.inputs.contains { bluetoothPorts.contains($0.portType) }
            || route.outputs.contains { bluetoothPorts.contains($0.portType) }
    }
}

enum KeyboardAudioCaptureFailure: Error, Equatable, Sendable {
    case insufficientMemory(availableBytes: Int, requiredBytes: Int)
    case permissionDenied
    case lockdownOrUnavailable
    case handshakeTimeout
    case webContentTerminated
    case suspendedBySystem
}

@MainActor
protocol KeyboardAudioCapturing: AnyObject {
    var onPCMChunk: ((Data, Float) -> Void)? { get set }
    var onFailure: ((KeyboardAudioCaptureFailure) -> Void)? { get set }
    var onInterrupted: ((KeyboardAudioCaptureFailure) -> Void)? { get set }

    func attach(to hostView: UIView)
    func startCapture() async -> Result<Void, KeyboardAudioCaptureFailure>
    func stopCapture()
}

/// Hidden `1×1 pt`, `alpha = 0.01`, `.nonPersistent()` `WKWebView` audio capture bridge implementing all
/// 7 Phase-0 engineering guardrails:
/// 1. 1×1 pt, `alpha = 0.01` (`isHidden = false`, `isUserInteractionEnabled = false`) mounted in keyboard view.
/// 2. `.nonPersistent()` data store, `https://flowdown-keyboard.invalid/` origin, zero external navigation,
///    `WKUIDelegate` grants `.microphone` ONLY for `flowdown-keyboard.invalid`.
/// 3. Preloads static HTML only; creates `AudioContext` + calls `getUserMedia` strictly on mic tap.
/// 4. Downsamples to 16 kHz Mono Int16 PCM (~20-40 ms chunks) over `WKScriptMessageHandler`; appends `; 0`
///    on every async JS eval.
/// 5. Dead-man switch: 1 s Swift heartbeat, 500 ms JS watchdog, 3 s timeout + `pagehide` / `track.onended`.
/// 6. Process termination reload + 1 s wall-clock jump detector to preserve recovery audio.
/// 7. `os_proc_available_memory()` gate (32 MB cold / 24 MB warm) + 3 s built-in / 8 s Bluetooth handshake timeout.
@MainActor
final class WebViewAudioCapture: NSObject, KeyboardAudioCapturing {
    static let secureOriginHost = "flowdown-keyboard.invalid"
    static let secureBaseURL = URL(string: "https://flowdown-keyboard.invalid/")!
    private static let chunkHandlerName = "fdAudioChunk"
    private static let eventHandlerName = "fdAudioEvent"
    private static let logger = os.Logger(subsystem: "wiki.qaq.flow.keyboard", category: "WebViewAudioCapture")

    var onPCMChunk: ((Data, Float) -> Void)?
    var onFailure: ((KeyboardAudioCaptureFailure) -> Void)?
    var onInterrupted: ((KeyboardAudioCaptureFailure) -> Void)?

    private let memoryGate: KeyboardMemoryGate
    private var webView: WKWebView?
    private var isPageLoaded = false
    private var isLoadingCaptureHTML = false
    private(set) var isCapturing = false
    private var nextSessionID: Int = 0
    private(set) var activeSessionID: Int?
    private var didActivateAudioSession = false
    private var heartbeatTimer: Timer?
    private var lastHeartbeatWallDate: Date?
    private var handshakeContinuation: CheckedContinuation<Result<Void, KeyboardAudioCaptureFailure>, Never>?
    private var handshakeTimeoutTask: Task<Void, Never>?

    var isHeartbeatActiveForTesting: Bool { heartbeatTimer != nil }
    var hasPendingHandshakeForTesting: Bool { handshakeContinuation != nil }
    var didActivateAudioSessionForTesting: Bool { didActivateAudioSession }

    init(memoryGate: KeyboardMemoryGate = KeyboardMemoryGate()) {
        self.memoryGate = memoryGate
        super.init()
    }

    deinit {
        heartbeatTimer?.invalidate()
        handshakeTimeoutTask?.cancel()
        if let continuation = handshakeContinuation {
            handshakeContinuation = nil
            continuation.resume(returning: .failure(.suspendedBySystem))
        }
    }

    func attach(to hostView: UIView) {
        if let existing = webView {
            if existing.superview !== hostView {
                hostView.addSubview(existing)
                existing.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            }
            return
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let userContent = WKUserContentController()
        let trampoline = WeakScriptMessageProxy(target: self)
        userContent.add(trampoline, name: Self.chunkHandlerName)
        userContent.add(trampoline, name: Self.eventHandlerName)
        config.userContentController = userContent

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        view.isHidden = false
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.isOpaque = false
        view.backgroundColor = .clear
        view.navigationDelegate = self
        view.uiDelegate = self
        view.accessibilityElementsHidden = true
        hostView.addSubview(view)
        webView = view

        loadCaptureHTML(in: view)
    }

    func startCapture() async -> Result<Void, KeyboardAudioCaptureFailure> {
        let gateDecision = memoryGate.check(webViewLoaded: isPageLoaded)
        if case let .insufficientMemory(available, required) = gateDecision {
            return .failure(.insufficientMemory(availableBytes: available, requiredBytes: required))
        }

        guard let webView else {
            return .failure(.lockdownOrUnavailable)
        }

        if !isPageLoaded {
            if !isLoadingCaptureHTML {
                loadCaptureHTML(in: webView)
            }
            var retriedAfterFailure = false
            for _ in 0 ..< 25 where !isPageLoaded {
                if Task.isCancelled {
                    return .failure(.suspendedBySystem)
                }
                if !isLoadingCaptureHTML, !retriedAfterFailure {
                    retriedAfterFailure = true
                    loadCaptureHTML(in: webView)
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard isPageLoaded else {
                return .failure(.handshakeTimeout)
            }
        }

        let timeoutSeconds = AudioCaptureWatchdogPolicy.handshakeTimeout(
            isBluetoothRoute: AudioCaptureWatchdogPolicy.isBluetoothAudioRouteActive(),
        )
        return await awaitHandshake(timeoutSeconds: timeoutSeconds) { sessionID in
            webView.evaluateJavaScript("window.__fdStartCapture(\(sessionID)); 0", completionHandler: nil)
        }
    }

    func stopCapture() {
        stopCaptureInternal(handshakeFailure: .suspendedBySystem, notifyJS: true)
    }

    /// Directly feeds a script message payload for deterministic unit testing of handshake resolution,
    /// cancellation/deinit continuation cleanup, and orphan `"started"` / stale `sessionId` rejection.
    func handleScriptMessageBody(_ body: [String: Any]) {
        if body["pcm"] != nil || (body["type"] as? String) == "pcm" {
            handleChunkMessageBody(body)
        } else {
            handleEventMessageBody(body)
        }
    }

    /// Starts a handshake wait using the production continuation & timeout path without evaluating JS in a `WKWebView`.
    func beginHandshakeForTesting(timeoutSeconds: TimeInterval = 5.0) async -> Result<Void, KeyboardAudioCaptureFailure> {
        await awaitHandshake(timeoutSeconds: timeoutSeconds) { _ in }
    }

    /// Registers an externally-owned handshake continuation so unit tests can verify `deinit` and `stopCapture()`
    /// safely resume pending continuations without retaining `self` on an active async stack frame.
    @discardableResult
    func registerHandshakeContinuationForTesting(
        _ continuation: CheckedContinuation<Result<Void, KeyboardAudioCaptureFailure>, Never>,
    ) -> Int {
        stopCaptureInternal(handshakeFailure: .suspendedBySystem, notifyJS: false)
        let sessionID = allocateSessionID()
        handshakeContinuation = continuation
        return sessionID
    }

    static func isAllowedCaptureURL(_ url: URL) -> Bool {
        if url.absoluteString == "about:blank" {
            return true
        }
        return url.scheme?.lowercased() == "https" && url.host?.lowercased() == secureOriginHost
    }

    static func isAllowedMediaOrigin(protocol originProtocol: String, host: String) -> Bool {
        originProtocol.lowercased() == "https" && host.lowercased() == secureOriginHost
    }

    private func allocateSessionID() -> Int {
        nextSessionID += 1
        activeSessionID = nextSessionID
        return nextSessionID
    }

    private func awaitHandshake(
        timeoutSeconds: TimeInterval,
        triggerStart: (Int) -> Void,
    ) async -> Result<Void, KeyboardAudioCaptureFailure> {
        // Safely terminate any prior active capture or pending handshake before starting a new session.
        stopCaptureInternal(handshakeFailure: .suspendedBySystem, notifyJS: true)

        let sessionID = allocateSessionID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || self.activeSessionID != sessionID {
                    if self.activeSessionID == sessionID {
                        self.stopCaptureInternal(handshakeFailure: .suspendedBySystem, notifyJS: true)
                    }
                    continuation.resume(returning: .failure(.suspendedBySystem))
                    return
                }
                self.handshakeContinuation = continuation
                self.handshakeTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(timeoutSeconds))
                    guard let self,
                          !Task.isCancelled,
                          self.activeSessionID == sessionID,
                          self.handshakeContinuation != nil
                    else { return }
                    self.stopCaptureInternal(handshakeFailure: .handshakeTimeout, notifyJS: true)
                }
                triggerStart(sessionID)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID else { return }
                self.stopCaptureInternal(handshakeFailure: .suspendedBySystem, notifyJS: true)
            }
        }
    }

    private func stopCaptureInternal(
        handshakeFailure: KeyboardAudioCaptureFailure,
        notifyJS: Bool,
    ) {
        let hadActiveWork = isCapturing || activeSessionID != nil || handshakeContinuation != nil
        let shouldDeactivateAudioSession = didActivateAudioSession
        activeSessionID = nil
        isCapturing = false
        didActivateAudioSession = false
        stopTimersOnly()

        if notifyJS, hadActiveWork, let webView {
            webView.evaluateJavaScript("window.__fdStopCapture(); 0", completionHandler: nil)
        }
        if shouldDeactivateAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        resolveHandshake(.failure(handshakeFailure))
    }

    private func loadCaptureHTML(in view: WKWebView) {
        isPageLoaded = false
        isLoadingCaptureHTML = true
        view.loadHTMLString(Self.captureHTML, baseURL: Self.secureBaseURL)
    }

    private func resolveHandshake(_ result: Result<Void, KeyboardAudioCaptureFailure>) {
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        guard let continuation = handshakeContinuation else { return }
        handshakeContinuation = nil
        continuation.resume(returning: result)
    }

    private func startHeartbeat(for sessionID: Int) {
        stopTimersOnly()
        lastHeartbeatWallDate = Date()
        let timer = Timer.scheduledTimer(
            withTimeInterval: AudioCaptureWatchdogPolicy.swiftHeartbeatInterval,
            repeats: true,
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleHeartbeatTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
        webView?.evaluateJavaScript("window.__fdHeartbeat(\(sessionID)); 0", completionHandler: nil)
    }

    private func stopTimersOnly() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        lastHeartbeatWallDate = nil
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
    }

    private func handleHeartbeatTick() {
        guard isCapturing, let activeSessionID else {
            stopTimersOnly()
            return
        }
        let now = Date()
        if let previous = lastHeartbeatWallDate,
           AudioCaptureWatchdogPolicy.detectedWallClockJump(
               expectedDelta: AudioCaptureWatchdogPolicy.swiftHeartbeatInterval,
               actualWallDelta: now.timeIntervalSince(previous),
           )
        {
            Self.logger.notice("Wall-clock jump detected during keyboard audio capture")
            stopCaptureInternal(handshakeFailure: .suspendedBySystem, notifyJS: true)
            onInterrupted?(.suspendedBySystem)
            return
        }
        lastHeartbeatWallDate = now
        webView?.evaluateJavaScript("window.__fdHeartbeat(\(activeSessionID)); 0", completionHandler: nil)
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else { return }
        if message.name == Self.chunkHandlerName {
            handleChunkMessageBody(dict)
        } else if message.name == Self.eventHandlerName {
            handleEventMessageBody(dict)
        }
    }

    private func handleChunkMessageBody(_ dict: [String: Any]) {
        guard isCapturing,
              let activeSessionID,
              let messageSessionID = (dict["sessionId"] as? NSNumber)?.intValue,
              messageSessionID == activeSessionID,
              let base64 = dict["pcm"] as? String,
              let pcmData = Data(base64Encoded: base64),
              !pcmData.isEmpty
        else { return }
        let level = (dict["rms"] as? NSNumber)?.floatValue ?? KeyboardWAVRecorder.normalizedLevel(forPCM16: pcmData)
        onPCMChunk?(pcmData, level)
    }

    private func handleEventMessageBody(_ dict: [String: Any]) {
        guard let eventType = dict["type"] as? String else { return }
        let messageSessionID = (dict["sessionId"] as? NSNumber)?.intValue

        switch eventType {
        case "started":
            guard let activeSessionID,
                  let messageSessionID,
                  messageSessionID == activeSessionID,
                  handshakeContinuation != nil,
                  !isCapturing
            else {
                // Ignore late/orphan "started" messages and NEVER start the 1s heartbeat/watchdog
                // when no matching session is awaiting handshake.
                if let messageSessionID, activeSessionID == nil {
                    webView?.evaluateJavaScript("window.__fdStopCapture(\(messageSessionID)); 0", completionHandler: nil)
                }
                return
            }
            isCapturing = true
            didActivateAudioSession = true
            startHeartbeat(for: activeSessionID)
            resolveHandshake(.success(()))
        case "hb":
            guard isCapturing,
                  let activeSessionID,
                  let messageSessionID,
                  messageSessionID == activeSessionID
            else { return }
        case "error":
            guard let activeSessionID,
                  let messageSessionID,
                  messageSessionID == activeSessionID,
                  isCapturing || handshakeContinuation != nil
            else { return }
            let code = (dict["code"] as? String ?? "").lowercased()
            let failure: KeyboardAudioCaptureFailure = if code.contains("notallowed") || code.contains("permission") {
                .permissionDenied
            } else {
                .lockdownOrUnavailable
            }
            let hadHandshake = handshakeContinuation != nil
            stopCaptureInternal(handshakeFailure: failure, notifyJS: false)
            if !hadHandshake {
                onFailure?(failure)
            }
        case "ended":
            guard isCapturing,
                  let activeSessionID,
                  let messageSessionID,
                  messageSessionID == activeSessionID
            else { return }
            stopCaptureInternal(handshakeFailure: .suspendedBySystem, notifyJS: false)
            onInterrupted?(.suspendedBySystem)
        default:
            break
        }
    }

    // MARK: - Embedded Capture HTML/JS

    static let captureHTML: String = """
    <!doctype html>
    <html>
    <head><meta charset="utf-8"></head>
    <body>
    <script>
    (function () {
      var TARGET_RATE = 16000;
      var CHUNK_SAMPLES = 480;
      var WATCHDOG_INTERVAL_MS = \(AudioCaptureWatchdogPolicy.jsWatchdogCheckIntervalMs);
      var DEAD_MAN_TIMEOUT_MS = \(AudioCaptureWatchdogPolicy.jsDeadManTimeoutMs);

      var audioContext = null;
      var mediaStream = null;
      var sourceNode = null;
      var processorNode = null;
      var silentGain = null;
      var watchdogTimer = null;
      var lastHeartbeat = 0;
      var isRunning = false;
      var activeSessionId = 0;
      var nextSessionId = 0;
      var pcmCarry = [];

      // Continuous cross-buffer resampling state (handles <16 kHz upsampling and >16 kHz downsampling).
      var lastInputRate = 0;
      var dsSum = 0;
      var dsCount = 0;
      var hasPrevSample = false;
      var prevSample = 0;
      var resamplePos = 0;

      function resetResampler() {
        pcmCarry = [];
        lastInputRate = 0;
        dsSum = 0;
        dsCount = 0;
        hasPrevSample = false;
        prevSample = 0;
        resamplePos = 0;
      }

      function stopStreamTracks(stream) {
        if (!stream) return;
        try {
          var tracks = stream.getTracks();
          for (var i = 0; i < tracks.length; i++) {
            tracks[i].onended = null;
            tracks[i].stop();
          }
        } catch (e) {}
      }

      function postEvent(type, code, sessionId) {
        try {
          window.webkit.messageHandlers.fdAudioEvent.postMessage({
            type: type,
            code: code || "",
            sessionId: sessionId || 0
          });
        } catch (e) {}
      }

      function bytesToBase64(bytes) {
        var binary = "";
        var chunk = 0x8000;
        for (var i = 0; i < bytes.length; i += chunk) {
          binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
        }
        return btoa(binary);
      }

      function resampleAndEmit(inputFloat32, inputRate, sessionId) {
        if (!isRunning || activeSessionId !== sessionId || !inputFloat32 || inputFloat32.length === 0) return;
        if (!inputRate || inputRate <= 0) return;

        if (lastInputRate !== inputRate) {
          lastInputRate = inputRate;
          dsSum = 0;
          dsCount = 0;
          hasPrevSample = false;
          prevSample = 0;
          resamplePos = 0;
        }

        var len = inputFloat32.length;
        var step = inputRate / TARGET_RATE;

        if (Math.abs(inputRate - TARGET_RATE) < 1) {
          for (var i = 0; i < len; i++) {
            pcmCarry.push(inputFloat32[i]);
          }
        } else if (step > 1) {
          // Area-integrating fractional accumulator: preserves every sample across buffer boundaries
          // for both integer (48 kHz -> 16 kHz) and fractional (44.1 kHz -> 16 kHz) downsampling.
          for (var i = 0; i < len; i++) {
            var x = inputFloat32[i];
            var rem = 1.0;
            while (rem > 0) {
              var need = step - dsCount;
              if (rem >= need - 1e-12) {
                dsSum += x * need;
                pcmCarry.push(dsSum / step);
                dsSum = 0;
                dsCount = 0;
                rem -= need;
                if (rem < 1e-12) rem = 0;
              } else {
                dsSum += x * rem;
                dsCount += rem;
                rem = 0;
              }
            }
          }
        } else {
          // Continuous linear interpolation across buffer boundaries for <16 kHz inputs (e.g. 8 kHz Bluetooth SCO).
          if (!hasPrevSample) {
            prevSample = inputFloat32[0];
            hasPrevSample = true;
            resamplePos = 0;
          }
          while (resamplePos < len - 1) {
            var idx = Math.floor(resamplePos);
            var frac = resamplePos - idx;
            var s0 = idx < 0 ? prevSample : inputFloat32[idx];
            var s1 = inputFloat32[idx + 1];
            pcmCarry.push(s0 + (s1 - s0) * frac);
            resamplePos += step;
          }
          prevSample = inputFloat32[len - 1];
          resamplePos -= len;
          if (resamplePos < -1) resamplePos = -1;
        }

        while (pcmCarry.length >= CHUNK_SAMPLES) {
          var slice = pcmCarry.splice(0, CHUNK_SAMPLES);
          var buffer = new ArrayBuffer(CHUNK_SAMPLES * 2);
          var view = new DataView(buffer);
          var sumSq = 0;
          for (var s = 0; s < CHUNK_SAMPLES; s++) {
            var v = Math.max(-1, Math.min(1, slice[s]));
            sumSq += v * v;
            view.setInt16(s * 2, v < 0 ? v * 0x8000 : v * 0x7FFF, true);
          }
          var rms = Math.min(1, Math.sqrt(sumSq / CHUNK_SAMPLES) * 3.6);
          try {
            window.webkit.messageHandlers.fdAudioChunk.postMessage({
              type: "pcm",
              sessionId: sessionId,
              pcm: bytesToBase64(new Uint8Array(buffer)),
              rms: rms
            });
          } catch (e) {}
        }
      }

      function tearDown(notifyEnded) {
        var wasRunning = isRunning;
        var endedSessionId = activeSessionId;
        activeSessionId = 0;
        isRunning = false;
        resetResampler();
        if (watchdogTimer) { clearInterval(watchdogTimer); watchdogTimer = null; }
        try { if (processorNode) { processorNode.disconnect(); processorNode.onaudioprocess = null; } } catch (e) {}
        try { if (sourceNode) { sourceNode.disconnect(); } } catch (e) {}
        try { if (silentGain) { silentGain.disconnect(); } } catch (e) {}
        processorNode = null;
        sourceNode = null;
        silentGain = null;
        if (mediaStream) {
          stopStreamTracks(mediaStream);
          mediaStream = null;
        }
        if (audioContext) {
          try { audioContext.close(); } catch (e) {}
          audioContext = null;
        }
        if (notifyEnded && wasRunning && endedSessionId > 0) {
          postEvent("ended", "", endedSessionId);
        }
      }

      window.__fdHeartbeat = function (expectedSessionId) {
        if (typeof expectedSessionId === "number" && expectedSessionId > 0 && activeSessionId !== expectedSessionId) {
          return;
        }
        if (!isRunning || activeSessionId <= 0) {
          return;
        }
        lastHeartbeat = Date.now();
        postEvent("hb", "", activeSessionId);
      };

      window.__fdStopCapture = function (expectedSessionId) {
        if (typeof expectedSessionId === "number" && expectedSessionId > 0 && activeSessionId !== expectedSessionId) {
          return;
        }
        tearDown(false);
      };

      window.__fdStartCapture = function (requestedSessionId) {
        tearDown(false);
        var sessionId;
        if (typeof requestedSessionId === "number" && requestedSessionId > 0) {
          sessionId = requestedSessionId;
          if (sessionId > nextSessionId) nextSessionId = sessionId;
        } else {
          sessionId = ++nextSessionId;
        }
        activeSessionId = sessionId;

        if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== "function") {
          activeSessionId = 0;
          postEvent("error", "unavailable", sessionId);
          return;
        }
        lastHeartbeat = Date.now();
        navigator.mediaDevices.getUserMedia({
          audio: {
            channelCount: 1,
            echoCancellation: true,
            noiseSuppression: true,
            autoGainControl: true
          },
          video: false
        }).then(function (stream) {
          if (activeSessionId !== sessionId) {
            stopStreamTracks(stream);
            return;
          }
          var AudioCtx = window.AudioContext || window.webkitAudioContext;
          if (!AudioCtx) {
            stopStreamTracks(stream);
            if (activeSessionId === sessionId) {
              activeSessionId = 0;
              postEvent("error", "no_audio_context", sessionId);
            }
            return;
          }
          var ctx = new AudioCtx();
          mediaStream = stream;
          audioContext = ctx;
          resetResampler();

          var tracks = stream.getAudioTracks();
          for (var i = 0; i < tracks.length; i++) {
            tracks[i].onended = function () {
              if (activeSessionId === sessionId) {
                tearDown(true);
              }
            };
          }
          sourceNode = ctx.createMediaStreamSource(stream);
          processorNode = ctx.createScriptProcessor(1024, 1, 1);
          silentGain = ctx.createGain();
          silentGain.gain.value = 0;
          processorNode.onaudioprocess = function (ev) {
            if (!isRunning || activeSessionId !== sessionId) return;
            var ch = ev.inputBuffer.getChannelData(0);
            resampleAndEmit(ch, ctx.sampleRate || 48000, sessionId);
          };
          sourceNode.connect(processorNode);
          processorNode.connect(silentGain);
          silentGain.connect(ctx.destination);

          var ensureRunning = (ctx.state === "running")
            ? Promise.resolve()
            : (typeof ctx.resume === "function" ? ctx.resume() : Promise.resolve());

          return ensureRunning.then(function () {
            if (activeSessionId !== sessionId || audioContext !== ctx) {
              stopStreamTracks(stream);
              try { ctx.close(); } catch (e) {}
              return;
            }
            if (ctx.state !== "running") {
              tearDown(false);
              postEvent("error", "audio_context_suspended", sessionId);
              return;
            }
            isRunning = true;
            lastHeartbeat = Date.now();
            watchdogTimer = setInterval(function () {
              if (!isRunning || activeSessionId !== sessionId) return;
              if (Date.now() - lastHeartbeat > DEAD_MAN_TIMEOUT_MS) {
                tearDown(true);
              }
            }, WATCHDOG_INTERVAL_MS);
            postEvent("started", "", sessionId);
          });
        }).catch(function (err) {
          if (activeSessionId !== sessionId) {
            return;
          }
          tearDown(false);
          postEvent("error", (err && err.name) ? err.name : "failed", sessionId);
        });
      };

      window.addEventListener("pagehide", function () { tearDown(true); });
      document.addEventListener("visibilitychange", function () {
        if (document.hidden) { tearDown(true); }
      });
    })();
    </script>
    </body>
    </html>
    """
}

extension WebViewAudioCapture: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
        isLoadingCaptureHTML = false
        if let url = webView.url {
            if Self.isAllowedCaptureURL(url) {
                isPageLoaded = true
            }
        } else {
            isPageLoaded = true
        }
    }

    func webView(_: WKWebView, didFail _: WKNavigation!, withError _: Error) {
        isLoadingCaptureHTML = false
    }

    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError _: Error) {
        isLoadingCaptureHTML = false
    }

    func webView(
        _: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void,
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if Self.isAllowedCaptureURL(url) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(
        _: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame _: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void,
    ) {
        if Self.isAllowedMediaOrigin(protocol: origin.protocol, host: origin.host), type == .microphone {
            decisionHandler(.grant)
        } else {
            decisionHandler(.deny)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Self.logger.notice("Hidden keyboard WebContent process terminated; reloading")
        let wasCapturing = isCapturing
        let hadHandshake = handshakeContinuation != nil
        isPageLoaded = false
        isLoadingCaptureHTML = false
        stopCaptureInternal(handshakeFailure: .webContentTerminated, notifyJS: false)
        if !hadHandshake, wasCapturing {
            onInterrupted?(.webContentTerminated)
        }
        loadCaptureHTML(in: webView)
    }
}

private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    private weak var target: WebViewAudioCapture?

    init(target: WebViewAudioCapture) {
        self.target = target
    }

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        Task { @MainActor [weak target] in
            target?.handleScriptMessage(message)
        }
    }
}
