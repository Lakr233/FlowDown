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
    private var isCapturing = false
    private var heartbeatTimer: Timer?
    private var lastHeartbeatWallDate: Date?
    private var handshakeContinuation: CheckedContinuation<Result<Void, KeyboardAudioCaptureFailure>, Never>?
    private var handshakeTimeoutTask: Task<Void, Never>?

    init(memoryGate: KeyboardMemoryGate = KeyboardMemoryGate()) {
        self.memoryGate = memoryGate
        super.init()
    }

    deinit {
        heartbeatTimer?.invalidate()
        handshakeTimeoutTask?.cancel()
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
            loadCaptureHTML(in: webView)
            for _ in 0 ..< 25 where !isPageLoaded {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard isPageLoaded else {
                return .failure(.handshakeTimeout)
            }
        }

        stopTimersOnly()
        let timeoutSeconds = AudioCaptureWatchdogPolicy.handshakeTimeout(
            isBluetoothRoute: AudioCaptureWatchdogPolicy.isBluetoothAudioRouteActive(),
        )

        return await withCheckedContinuation { continuation in
            handshakeContinuation = continuation
            handshakeTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard let self, self.handshakeContinuation != nil else { return }
                self.stopCapture()
                self.resolveHandshake(.failure(.handshakeTimeout))
            }
            webView.evaluateJavaScript("window.__fdStartCapture(); 0", completionHandler: nil)
        }
    }

    func stopCapture() {
        let wasCapturing = isCapturing
        isCapturing = false
        stopTimersOnly()
        if wasCapturing || webView != nil {
            webView?.evaluateJavaScript("window.__fdStopCapture(); 0", completionHandler: nil)
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func loadCaptureHTML(in view: WKWebView) {
        isPageLoaded = false
        view.loadHTMLString(Self.captureHTML, baseURL: Self.secureBaseURL)
    }

    private func resolveHandshake(_ result: Result<Void, KeyboardAudioCaptureFailure>) {
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
        guard let continuation = handshakeContinuation else { return }
        handshakeContinuation = nil
        continuation.resume(returning: result)
    }

    private func startHeartbeat() {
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
        webView?.evaluateJavaScript("window.__fdHeartbeat(); 0", completionHandler: nil)
    }

    private func stopTimersOnly() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        lastHeartbeatWallDate = nil
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
    }

    private func handleHeartbeatTick() {
        guard isCapturing else {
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
            stopCapture()
            onInterrupted?(.suspendedBySystem)
            return
        }
        lastHeartbeatWallDate = now
        webView?.evaluateJavaScript("window.__fdHeartbeat(); 0", completionHandler: nil)
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        if message.name == Self.chunkHandlerName {
            guard isCapturing,
                  let dict = message.body as? [String: Any],
                  let base64 = dict["pcm"] as? String,
                  let pcmData = Data(base64Encoded: base64),
                  !pcmData.isEmpty
            else { return }
            let level = (dict["rms"] as? NSNumber)?.floatValue ?? KeyboardWAVRecorder.normalizedLevel(forPCM16: pcmData)
            onPCMChunk?(pcmData, level)
            return
        }

        guard message.name == Self.eventHandlerName,
              let dict = message.body as? [String: Any],
              let eventType = dict["type"] as? String
        else { return }

        switch eventType {
        case "started":
            isCapturing = true
            startHeartbeat()
            resolveHandshake(.success(()))
        case "error":
            let code = (dict["code"] as? String ?? "").lowercased()
            let failure: KeyboardAudioCaptureFailure = if code.contains("notallowed") || code.contains("permission") {
                .permissionDenied
            } else {
                .lockdownOrUnavailable
            }
            isCapturing = false
            stopTimersOnly()
            if handshakeContinuation != nil {
                resolveHandshake(.failure(failure))
            } else {
                onFailure?(failure)
            }
        case "ended":
            guard isCapturing else { return }
            isCapturing = false
            stopTimersOnly()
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
      var pcmCarry = [];

      function postEvent(type, code) {
        try {
          window.webkit.messageHandlers.fdAudioEvent.postMessage({ type: type, code: code || "" });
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

      function downsampleAndEmit(inputFloat32, inputRate) {
        if (!isRunning || !inputFloat32 || inputFloat32.length === 0) return;
        var ratio = inputRate / TARGET_RATE;
        if (ratio <= 1.01) {
          for (var i = 0; i < inputFloat32.length; i++) {
            pcmCarry.push(inputFloat32[i]);
          }
        } else {
          var outLen = Math.floor(inputFloat32.length / ratio);
          for (var j = 0; j < outLen; j++) {
            var start = Math.floor(j * ratio);
            var end = Math.min(inputFloat32.length, Math.floor((j + 1) * ratio));
            var sum = 0;
            var count = Math.max(1, end - start);
            for (var k = start; k < end; k++) { sum += inputFloat32[k]; }
            pcmCarry.push(sum / count);
          }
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
              pcm: bytesToBase64(new Uint8Array(buffer)),
              rms: rms
            });
          } catch (e) {}
        }
      }

      function tearDown(notifyEnded) {
        var wasRunning = isRunning;
        isRunning = false;
        pcmCarry = [];
        if (watchdogTimer) { clearInterval(watchdogTimer); watchdogTimer = null; }
        try { if (processorNode) { processorNode.disconnect(); processorNode.onaudioprocess = null; } } catch (e) {}
        try { if (sourceNode) { sourceNode.disconnect(); } } catch (e) {}
        try { if (silentGain) { silentGain.disconnect(); } } catch (e) {}
        processorNode = null;
        sourceNode = null;
        silentGain = null;
        if (mediaStream) {
          try {
            var tracks = mediaStream.getTracks();
            for (var i = 0; i < tracks.length; i++) {
              tracks[i].onended = null;
              tracks[i].stop();
            }
          } catch (e) {}
          mediaStream = null;
        }
        if (audioContext) {
          try { audioContext.close(); } catch (e) {}
          audioContext = null;
        }
        if (notifyEnded && wasRunning) { postEvent("ended", ""); }
      }

      window.__fdHeartbeat = function () {
        lastHeartbeat = Date.now();
      };

      window.__fdStopCapture = function () {
        tearDown(false);
      };

      window.__fdStartCapture = function () {
        tearDown(false);
        if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== "function") {
          postEvent("error", "unavailable");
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
          mediaStream = stream;
          var AudioCtx = window.AudioContext || window.webkitAudioContext;
          if (!AudioCtx) {
            tearDown(false);
            postEvent("error", "no_audio_context");
            return;
          }
          audioContext = new AudioCtx();
          var tracks = stream.getAudioTracks();
          for (var i = 0; i < tracks.length; i++) {
            tracks[i].onended = function () { tearDown(true); };
          }
          sourceNode = audioContext.createMediaStreamSource(stream);
          processorNode = audioContext.createScriptProcessor(1024, 1, 1);
          silentGain = audioContext.createGain();
          silentGain.gain.value = 0;
          processorNode.onaudioprocess = function (ev) {
            if (!isRunning) return;
            var ch = ev.inputBuffer.getChannelData(0);
            downsampleAndEmit(ch, audioContext ? audioContext.sampleRate : 48000);
          };
          sourceNode.connect(processorNode);
          processorNode.connect(silentGain);
          silentGain.connect(audioContext.destination);

          isRunning = true;
          lastHeartbeat = Date.now();
          watchdogTimer = setInterval(function () {
            if (!isRunning) return;
            if (Date.now() - lastHeartbeat > DEAD_MAN_TIMEOUT_MS) {
              tearDown(true);
            }
          }, WATCHDOG_INTERVAL_MS);

          if (audioContext.state === "suspended" && audioContext.resume) {
            audioContext.resume().catch(function () {});
          }
          postEvent("started", "");
        }).catch(function (err) {
          tearDown(false);
          postEvent("error", (err && err.name) ? err.name : "failed");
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
        if webView.url?.host == Self.secureOriginHost || webView.url == nil {
            isPageLoaded = true
        }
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
        if url.absoluteString == "about:blank" || url.host?.lowercased() == Self.secureOriginHost {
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
        if origin.host.lowercased() == Self.secureOriginHost, type == .microphone {
            decisionHandler(.grant)
        } else {
            decisionHandler(.deny)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Self.logger.notice("Hidden keyboard WebContent process terminated; reloading")
        let wasCapturing = isCapturing
        isCapturing = false
        stopTimersOnly()
        if handshakeContinuation != nil {
            resolveHandshake(.failure(.webContentTerminated))
        } else if wasCapturing {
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
