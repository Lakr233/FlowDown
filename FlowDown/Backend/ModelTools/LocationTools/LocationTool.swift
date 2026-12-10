//
//  LocationTool.swift
//  FlowDown
//
//  Created on 2/28/25.
//

import ChatClientKit
import ConfigurableKit
import CoreLocation
import Foundation

final class MTLocationTool: NSObject, ConfigurableModelTool, @unchecked Sendable {
    static let maxCachedLocationAge: TimeInterval = 60
    static let maxAcceptableHorizontalAccuracy: CLLocationAccuracy = 500
    static let locationTimeout: Duration = .seconds(15)

    private var locationManager: CLLocationManager?
    private let geocoder = CLGeocoder()

    private var locationCompletion: ((Result<String, Error>) -> Void)?
    private var timeoutTask: Task<Void, Never>?
    private var currentLocale: Locale = .current
    private var isGeocoding = false

    var interfaceName: String {
        String(localized: "Current Location")
    }

    var argumentOrder: [String] {
        ["locale"]
    }

    var definition: ChatRequestBody.Tool {
        .function(
            name: "get_current_location",
            description:
            "Get the user's current location as coordinates, accuracy, timestamp, and a structured address (country, city, street, postal code, and time zone where available).",
            parameters: [
                "type": "object",
                "properties": [
                    "locale": [
                        "type": "string",
                        "description": "Optional locale identifier for address formatting, e.g. \"en_US\". Omit to use the system locale.",
                    ],
                ],
                "required": [],
                "additionalProperties": false,
            ],
            strict: false,
        )
    }

    static var controlObject: ConfigurableObject {
        .init(
            icon: "location.circle",
            title: "Location Access",
            explain: "Allows LLM to access your current location information.",
            key: "wiki.qaq.ModelTools.LocationTool.enabled",
            defaultValue: true,
            annotation: .toggle,
        )
    }

    var access: ModelToolAccess {
        .privateData
    }

    /// Whether a cached `CLLocation` fix is fresh and accurate enough to use
    /// directly without requesting a new GPS/network fix.
    static func isFreshEnough(_ location: CLLocation, now: Date = .now) -> Bool {
        location.horizontalAccuracy >= 0
            && location.horizontalAccuracy <= maxAcceptableHorizontalAccuracy
            && abs(now.timeIntervalSince(location.timestamp)) <= maxCachedLocationAge
    }

    func execute(_ arguments: ModelToolArguments, context _: ModelToolContext) async throws -> ModelToolOutput {
        var locale: Locale = .current
        if let localeIdentifier = arguments.nonEmptyString("locale") {
            locale = Locale(identifier: localeIdentifier)
        }

        // The system answers this synchronously and can stall the main
        // thread, so ask before hopping there.
        guard CLLocationManager.locationServicesEnabled() else {
            throw ModelToolError.failure(String(localized: "Location services are disabled on this device."))
        }

        let text = try await requestLocation(locale: locale)
        return ModelToolOutput(text: text)
    }

    /// Starts a one-shot lookup on the main actor, where the location manager
    /// delivers its callbacks, and waits for the address with timeout protection.
    @MainActor
    private func requestLocation(locale: Locale) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            locationCompletion = { result in
                continuation.resume(with: result)
            }
            currentLocale = locale
            isGeocoding = false

            timeoutTask?.cancel()
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.locationTimeout)
                guard !Task.isCancelled else { return }
                let message = String(localized: "Timed out waiting for current location.")
                self?.finish(with: .failure(ModelToolError.failure(message)))
            }

            let manager = CLLocationManager()
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            locationManager = manager

            // App Store Review said don't ask for that
            switch manager.authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()

            case .denied, .restricted:
                let message = String(localized: "Location access is not available. Please check your device settings.")
                finish(with: .failure(ModelToolError.failure(message)))

            case .authorizedWhenInUse, .authorizedAlways:
                performLocationLookup()

            @unknown default:
                let message = String(localized: "Unknown authorization status for location services.")
                finish(with: .failure(ModelToolError.failure(message)))
            }
        }
    }

    @MainActor
    private func finish(with result: Result<String, Error>) {
        guard let completion = locationCompletion else { return }
        locationCompletion = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        locationManager?.delegate = nil
        locationManager = nil
        isGeocoding = false
        completion(result)
    }

    @MainActor
    private func performLocationLookup(deliveredLocation: CLLocation? = nil) {
        guard locationCompletion != nil else { return }

        // Both the authorization callback and the explicit check land here;
        // a second request on the same geocoder would cancel the first.
        guard !isGeocoding else { return }

        let targetLocation: CLLocation?
        if let deliveredLocation, deliveredLocation.horizontalAccuracy >= 0 {
            targetLocation = deliveredLocation
        } else if let cached = locationManager?.location, Self.isFreshEnough(cached) {
            targetLocation = cached
        } else {
            targetLocation = nil
        }

        guard let location = targetLocation else {
            locationManager?.requestLocation()
            return
        }

        isGeocoding = true
        let locale = currentLocale
        geocoder.reverseGeocodeLocation(location, preferredLocale: locale) { [weak self] placemarks, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    let message = String(localized: "Error getting location details: \(error.localizedDescription)")
                    self.finish(with: .failure(ModelToolError.failure(message)))
                    return
                }

                guard let placemark = placemarks?.first else {
                    self.finish(with: .failure(ModelToolError.failure(String(localized: "No location details found."))))
                    return
                }

                self.finish(with: .success(Self.describe(placemark, at: location)))
            }
        }
    }

    /// The address and fix metadata the model reads, one labelled field per line.
    static func describe(_ placemark: CLPlacemark, at location: CLLocation) -> String {
        var addressComponents = [String]()

        let latitude = location.coordinate.latitude
        let longitude = location.coordinate.longitude
        addressComponents.append(
            String(
                localized:
                "Coordinates: \(String(format: "%.6f", latitude)), \(String(format: "%.6f", longitude))",
            ),
        )

        if location.horizontalAccuracy >= 0 {
            let meters = Int(round(location.horizontalAccuracy))
            addressComponents.append(String(localized: "Accuracy: \(meters) meters"))
        }

        let timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime]
        timestampFormatter.timeZone = placemark.timeZone ?? .current
        let timestampString = timestampFormatter.string(from: location.timestamp)
        addressComponents.append(String(localized: "Timestamp: \(timestampString)"))

        if let name = placemark.name, !name.isEmpty {
            addressComponents.append(String(localized: "Name: \(name)"))
        }

        if let thoroughfare = placemark.thoroughfare {
            var street = thoroughfare
            if let subThoroughfare = placemark.subThoroughfare {
                street = subThoroughfare + " " + thoroughfare
            }
            addressComponents.append(String(localized: "Street: \(street)"))
        }

        if let locality = placemark.locality {
            addressComponents.append(String(localized: "City: \(locality)"))
        }

        if let administrativeArea = placemark.administrativeArea {
            addressComponents.append(
                String(localized: "State/Province: \(administrativeArea)"),
            )
        }

        if let postalCode = placemark.postalCode {
            addressComponents.append(
                String(localized: "Postal Code: \(postalCode)"),
            )
        }

        if let country = placemark.country {
            addressComponents.append(String(localized: "Country: \(country)"))
        }

        if let isoCountryCode = placemark.isoCountryCode {
            addressComponents.append(
                String(localized: "Country Code: \(isoCountryCode)"),
            )
        }

        if let timeZone = placemark.timeZone?.identifier {
            addressComponents.append(String(localized: "Time Zone: \(timeZone)"))
        }

        return String(
            localized: """
            Current Location Information:

            \(addressComponents.joined(separator: "\n"))
            """,
        )
    }
}

extension MTLocationTool: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch status {
            case .authorizedWhenInUse, .authorizedAlways:
                self.performLocationLookup()

            case .denied, .restricted:
                let message = String(localized: "Location access denied by user.")
                self.finish(with: .failure(ModelToolError.failure(message)))

            case .notDetermined:
                break

            @unknown default:
                let message = String(localized: "Unknown authorization status for location services.")
                self.finish(with: .failure(ModelToolError.failure(message)))
            }
        }
    }

    func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let latest = locations.last
        Task { @MainActor [weak self] in
            self?.performLocationLookup(deliveredLocation: latest)
        }
    }

    func locationManager(_: CLLocationManager, didFailWithError _: Error) {
        Task { @MainActor [weak self] in
            guard let self, !self.isGeocoding else { return }
            let message = String(localized: "Could not determine current location.")
            self.finish(with: .failure(ModelToolError.failure(message)))
        }
    }
}
