import AVKit
import ConfigurableKit
import CoreLocation
import EventKit
import Speech
import UIKit

extension SettingController.SettingContent {
    class PermissionController: SettingPageController {
        private static let cloudModelFooter: String.LocalizationValue =
            "Please note that if you use cloud-based models to process your request, your data may be sent to your service provider."

        private enum AuthDisplay {
            case authorized, notDetermined, restricted, denied, fullAccess, writeOnly, unknown

            var label: String {
                switch self {
                case .authorized: String(localized: "Authorized")
                case .notDetermined: String(localized: "Not Determined")
                case .restricted: String(localized: "Restricted")
                case .denied: String(localized: "Denied")
                case .fullAccess: String(localized: "Full Access")
                case .writeOnly: String(localized: "Write Only")
                case .unknown: String(localized: "Unknown")
                }
            }

            var isDestructive: Bool { self == .denied || self == .fullAccess || self == .writeOnly }
        }

        init() { super.init(title: "Permission List") }

        lazy var cameraUsage = makeInfoRow(icon: "camera", title: "Camera", description: "We use your camera to take picture. Your photo may be uploaded by your choice.")
        lazy var microphoneUsage = makeInfoRow(icon: "mic", title: "Microphone", description: "FlowDown uses your microphone for dictation. Audio is processed by the system, and is sent to another service only when you choose one.")
        lazy var speechRecognizeUsage = makeInfoRow(icon: "waveform", title: "Speech Recognition", description: "We use your audio data for speech recognition. Your data is processed by system; we do not collect that information.")
        lazy var lanUsage = makeInfoRow(icon: "network", title: "Local Area Network", description: "We require LAN access to interact with local service providers. We do not collect any information from your LAN.")
        lazy var calendarUsage = makeInfoRow(icon: "calendar", title: "Calendar", description: "We use calendar access to allow the assistant to view, create and modify events in your calendar. Calendar data is only accessed when you explicitly use calendar-related features.")
        lazy var remindersUsage = makeInfoRow(icon: "checklist", title: "Reminders", description: "We use Reminders access to allow the assistant to view, create, modify, complete and delete your reminders. Reminders data is only accessed when you explicitly use reminders-related features.")
        lazy var locationUsage = makeInfoRow(icon: "location.circle", title: "Location", description: "We use your location data to provide location-based services when requested. Your location is only accessed when you explicitly use location-related features.")

        override func viewDidLoad() {
            super.viewDidLoad()
            navigationItem.rightBarButtonItem = UIBarButtonItem.duoItem(
                title: String(localized: "Refresh"),
                symbol: "arrow.clockwise",
                accessibilityLabel: String(localized: "Refresh"),
                priority: .standard,
                primaryAction: UIAction { [weak self] _ in
                    guard let self else { return }
                    updateValues()
                    Indicator.present(title: "Refreshed", referencingView: view)
                },
            )
        }

        override func setupContentViews() {
            super.setupContentViews()
            #if !targetEnvironment(macCatalyst)
                addHeader("Media")
                addRow(cameraUsage)
            #endif
            addHeader("Audio")
            addRow(microphoneUsage)
            addRow(speechRecognizeUsage)
            addFooter("We have requested your system to prioritize local processing of your audio data. However, there still remains a possibility that your audio data may be sent to Apple’s servers for processing. We are unable to determine whether your data has been sent to Apple’s servers.")

            var cloudSections: [(String.LocalizationValue, ConfigurableInfoView)] = [("Calendar", calendarUsage), ("Reminders", remindersUsage)]
            #if !targetEnvironment(macCatalyst)
                cloudSections.append(("Location", locationUsage))
            #endif
            for (header, row) in cloudSections {
                addHeader(header)
                addRow(row)
                addFooter(Self.cloudModelFooter)
            }

            addHeader("Network")
            lanUsage.configure(value: String(localized: "Check"))
            lanUsage.setTapBlock { [weak self] view in
                self?.handleLANPermissionCheck(on: view)
            }
            addRow(lanUsage)

            addHeader("Shortcuts")
            addActionRow(icon: "gearshape", title: "Open Setting", description: "Open the setting page.") { _ in UIApplication.shared.openSettings() }
            #if !targetEnvironment(macCatalyst)
                addFooter("You can grant unrestricted pasteboard access in Settings for convenience.", zeroBottom: true, separator: false)
            #endif
            addFooter("To change the language used by the software, please go to the system settings.")
            updateValues()
        }

        func updateValues() {
            let refresh: @Sendable () -> Void = { [weak self] in Task { @MainActor [weak self] in self?.updateValues() } }
            let mapAV: (AVAuthorizationStatus) -> AuthDisplay = {
                switch $0 {
                case .authorized: .authorized
                case .notDetermined: .notDetermined
                case .restricted: .restricted
                case .denied: .denied
                @unknown default: .unknown
                }
            }
            let mapSpeech: (SFSpeechRecognizerAuthorizationStatus) -> AuthDisplay = {
                switch $0 {
                case .authorized: .authorized
                case .notDetermined: .notDetermined
                case .restricted: .restricted
                case .denied: .denied
                @unknown default: .unknown
                }
            }
            let mapEK: (EKAuthorizationStatus) -> AuthDisplay = {
                switch $0 {
                case .authorized: .authorized
                case .notDetermined: .notDetermined
                case .restricted: .restricted
                case .denied: .denied
                case .fullAccess: .fullAccess
                case .writeOnly: .writeOnly
                @unknown default: .unknown
                }
            }
            let mapCL: (CLAuthorizationStatus) -> AuthDisplay = {
                switch $0 {
                case .authorizedWhenInUse, .authorizedAlways: .authorized
                case .notDetermined: .notDetermined
                case .restricted: .restricted
                case .denied: .denied
                @unknown default: .unknown
                }
            }

            apply(mapAV(AVCaptureDevice.authorizationStatus(for: .video)), to: cameraUsage) { AVCaptureDevice.requestAccess(for: .video) { _ in refresh() } }
            apply(mapAV(AVCaptureDevice.authorizationStatus(for: .audio)), to: microphoneUsage) { AVCaptureDevice.requestAccess(for: .audio) { _ in refresh() } }
            apply(mapSpeech(SFSpeechRecognizer.authorizationStatus()), to: speechRecognizeUsage) { SFSpeechRecognizer.requestAuthorization { _ in refresh() } }
            apply(mapEK(EKEventStore.authorizationStatus(for: .event)), to: calendarUsage) { EKEventStore().requestFullAccessToEvents { _, _ in refresh() } }
            apply(mapEK(EKEventStore.authorizationStatus(for: .reminder)), to: remindersUsage) { EKEventStore().requestFullAccessToReminders { _, _ in refresh() } }
            let locationManager = CLLocationManager()
            apply(mapCL(locationManager.authorizationStatus), to: locationUsage) {
                locationManager.requestWhenInUseAuthorization()
                refresh()
            }
        }

        func handleLANPermissionCheck(
            on view: ConfigurableInfoView,
            hostName: String = ProcessInfo.processInfo.hostName,
            openSettings: @escaping @MainActor () -> Void = { UIApplication.shared.openSettings() },
        ) {
            if hostName.isEmpty || hostName.lowercased() == "localhost" {
                view.configure(value: String(localized: "Unable to Determine"), isDestructive: true)
                view.setTapBlock { _ in openSettings() }
            } else {
                view.configure(value: String(localized: "Authorized"))
                view.setTapBlock { _ in Indicator.present(title: "Authorized", referencingView: view) }
            }
        }

        private func apply(_ status: AuthDisplay, to view: ConfigurableInfoView, onNotDetermined: @escaping () -> Void) {
            view.configure(value: status.label, isDestructive: status.isDestructive)
            view.setTapBlock { _ in if status == .notDetermined { onNotDetermined() } else { UIApplication.shared.openSettings() } }
        }
    }
}
