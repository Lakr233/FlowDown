import ChatClientKit
import ConfigurableKit
import CoreLocation
import Foundation

final class MTLocationTool: NSObject, ConfigurableModelTool, @unchecked Sendable {
    static let maxCachedLocationAge: TimeInterval = 60
    static let maxAcceptableHorizontalAccuracy: CLLocationAccuracy = 500
    static let locationTimeout: Duration = .seconds(15)

    var makeLocationManager: @MainActor () -> CLLocationManager = { CLLocationManager() }
    private var locationManager: CLLocationManager?
    private let geocoder = CLGeocoder()
    /// Everybody waiting for the lookup that runs, the one who started it first.
    private var waiting: [(Result<String, Error>) -> Void] = []
    /// Tells an answer of a lookup that timed out from one of the lookup that runs.
    private var lookupID = 0
    private var timeoutTask: Task<Void, Never>?
    private var currentLocale: Locale = .current
    private var isGeocoding = false

    var interfaceName: String { String(localized: "Current Location") }
    var access: ModelToolAccess { .privateData }
    var toolName: String { "get_current_location" }
    var toolDescription: String {
        "Get the user's current location as coordinates, accuracy, timestamp, and a structured address (country, city, street, postal code, and time zone where available)."
    }
    var parameters: [ModelToolParameter] {
        [.str("locale", "Optional locale identifier for address formatting, e.g. \"en_US\". Omit to use the system locale.")]
    }
    static var controlObject: ConfigurableObject {
        toggleObject("location.circle", "Location Access", "Allows LLM to access your current location information.", "wiki.qaq.ModelTools.LocationTool.enabled")
    }

    static func isFreshEnough(_ location: CLLocation, now: Date = .now) -> Bool {
        location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= maxAcceptableHorizontalAccuracy
            && abs(now.timeIntervalSince(location.timestamp)) <= maxCachedLocationAge
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        let locale = arguments.nonEmptyString("locale").map(Locale.init(identifier:)) ?? .current
        // Ask off MainActor because locationServicesEnabled() can stall the main thread.
        guard CLLocationManager.locationServicesEnabled() else {
            throw ModelToolError.failure(String(localized: "Location services are disabled on this device."))
        }
        return try await ModelToolOutput(text: requestLocation(locale: locale))
    }

    @MainActor
    func requestLocation(locale: Locale) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            waiting.append { continuation.resume(with: $0) }
            guard waiting.count == 1 else { return }
            lookupID += 1
            currentLocale = locale
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.locationTimeout)
                guard !Task.isCancelled else { return }
                self?.finish(with: .failure(ModelToolError.failure(String(localized: "Timed out waiting for current location."))))
            }
            let manager = makeLocationManager()
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            locationManager = manager
            handleAuthorization(manager.authorizationStatus, manager: manager)
        }
    }

    @MainActor
    private func handleAuthorization(_ status: CLAuthorizationStatus, manager: CLLocationManager?) {
        switch status {
        case .notDetermined: manager?.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways: performLocationLookup()
        case .denied, .restricted:
            let message = manager != nil
                ? String(localized: "Location access is not available. Please check your device settings.")
                : String(localized: "Location access denied by user.")
            finish(with: .failure(ModelToolError.failure(message)))
        @unknown default:
            finish(with: .failure(ModelToolError.failure(String(localized: "Unknown authorization status for location services."))))
        }
    }

    @MainActor
    func finish(with result: Result<String, Error>) {
        guard !waiting.isEmpty else { return }
        let completions = waiting
        waiting = []
        timeoutTask?.cancel()
        timeoutTask = nil
        locationManager?.delegate = nil
        locationManager = nil
        if isGeocoding { geocoder.cancelGeocode() }
        isGeocoding = false
        for completion in completions { completion(result) }
    }

    @MainActor
    private func performLocationLookup(deliveredLocation: CLLocation? = nil) {
        // Guard against duplicate triggers cancelling an active geocode.
        guard !waiting.isEmpty, !isGeocoding else { return }
        let target = deliveredLocation.flatMap { $0.horizontalAccuracy >= 0 ? $0 : nil }
            ?? locationManager?.location.flatMap { Self.isFreshEnough($0) ? $0 : nil }
        guard let location = target else {
            locationManager?.requestLocation()
            return
        }
        isGeocoding = true
        let startedID = lookupID
        geocoder.reverseGeocodeLocation(location, preferredLocale: currentLocale) { [weak self] placemarks, error in
            Task { @MainActor [weak self] in
                guard let self, startedID == lookupID else { return }
                if let error {
                    finish(with: .failure(ModelToolError.failure(String(localized: "Error getting location details: \(error.localizedDescription)"))))
                } else if let placemark = placemarks?.first {
                    finish(with: .success(Self.describe(placemark, at: location)))
                } else {
                    finish(with: .failure(ModelToolError.failure(String(localized: "No location details found."))))
                }
            }
        }
    }

    static func describe(_ placemark: CLPlacemark, at location: CLLocation) -> String {
        let lat = String(format: "%.6f", location.coordinate.latitude)
        let lon = String(format: "%.6f", location.coordinate.longitude)
        var lines = [String(localized: "Coordinates: \(lat), \(lon)")]
        if location.horizontalAccuracy >= 0 { lines.append(String(localized: "Accuracy: \(Int(round(location.horizontalAccuracy))) meters")) }
        let timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime]
        timestampFormatter.timeZone = placemark.timeZone ?? .current
        lines.append(String(localized: "Timestamp: \(timestampFormatter.string(from: location.timestamp))"))
        if let name = placemark.name, !name.isEmpty { lines.append(String(localized: "Name: \(name)")) }
        if let thoroughfare = placemark.thoroughfare {
            let street = placemark.subThoroughfare.map { "\($0) \(thoroughfare)" } ?? thoroughfare
            lines.append(String(localized: "Street: \(street)"))
        }
        if let locality = placemark.locality { lines.append(String(localized: "City: \(locality)")) }
        if let area = placemark.administrativeArea { lines.append(String(localized: "State/Province: \(area)")) }
        if let postalCode = placemark.postalCode { lines.append(String(localized: "Postal Code: \(postalCode)")) }
        if let country = placemark.country { lines.append(String(localized: "Country: \(country)")) }
        if let code = placemark.isoCountryCode { lines.append(String(localized: "Country Code: \(code)")) }
        if let timeZone = placemark.timeZone?.identifier { lines.append(String(localized: "Time Zone: \(timeZone)")) }
        return String(localized: """
        Current Location Information:

        \(lines.joined(separator: "\n"))
        """)
    }
}

extension MTLocationTool: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in self?.handleAuthorization(status, manager: nil) }
    }

    func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let latest = locations.last
        Task { @MainActor [weak self] in self?.performLocationLookup(deliveredLocation: latest) }
    }

    func locationManager(_: CLLocationManager, didFailWithError _: Error) {
        Task { @MainActor [weak self] in
            guard let self, !isGeocoding else { return }
            finish(with: .failure(ModelToolError.failure(String(localized: "Could not determine current location."))))
        }
    }
}
