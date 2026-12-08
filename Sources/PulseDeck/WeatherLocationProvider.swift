import Combine
import CoreLocation
import Foundation

@MainActor final class WeatherLocationProvider: NSObject, ObservableObject, CLLocationManagerDelegate {
    enum Status {
        case needsPermission, locating, available, denied, unavailable
    }

    @Published private(set) var status = Status.needsPermission
    @Published private(set) var place: SavedPlace?
    private var manager: CLLocationManager?
    private var isRequesting = false
    private var authorizationDeadline: Date?
    private var nextAttempt = Date.distantPast
    private var validUntil = Date.distantPast
    private static let freshness: TimeInterval = 20 * 60
    private static let placeID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4))

    func refreshIfNeeded(now: Date = .now) {
        if place != nil, now >= validUntil {
            place = nil
        }
        refresh(now: now, userInitiated: false)
    }

    func requestExplicitly() {
        nextAttempt = .distantPast
        refresh(now: .now, userInitiated: true)
    }

    func discard() {
        guard manager != nil else { return }
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        isRequesting = false
        authorizationDeadline = nil
        nextAttempt = .distantPast
        validUntil = .distantPast
        if place != nil { place = nil }
        setStatus(.needsPermission)
    }

    private func refresh(now: Date, userInitiated: Bool) {
        let manager = locationManager()
        switch manager.authorizationStatus {
        case .notDetermined:
            clearReading(from: manager)
            guard userInitiated else {
                if let authorizationDeadline, now < authorizationDeadline { return }
                authorizationDeadline = nil
                setStatus(.needsPermission)
                return
            }
            authorizationDeadline = now.addingTimeInterval(60)
            setStatus(.locating)
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            authorizationDeadline = nil
            clearReading(from: manager)
            setStatus(.denied)
        case .authorizedAlways, .authorizedWhenInUse:
            authorizationDeadline = nil
            guard !isRequesting, now >= nextAttempt else {
                if place == nil, !isRequesting { setStatus(.unavailable) }
                return
            }
            isRequesting = true
            if place == nil { setStatus(.locating) }
            manager.requestLocation()
        @unknown default:
            authorizationDeadline = nil
            clearReading(from: manager)
            setStatus(.denied)
        }
    }

    private func clearReading(from manager: CLLocationManager) {
        if isRequesting {
            isRequesting = false
            manager.stopUpdatingLocation()
        }
        if place != nil { place = nil }
    }

    private func locationManager() -> CLLocationManager {
        if let manager { return manager }
        let manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.delegate = self
        self.manager = manager
        return manager
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self, self.manager === manager else { return }
            self.refreshIfNeeded()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            guard let self, self.manager === manager, self.isRequesting else { return }
            let now = Date.now
            self.isRequesting = false
            guard let sample = locations.reversed().first(where: { Self.isUsable($0, now: now) }) else {
                self.recordFailure(now: now)
                return
            }
            let place = Self.approximatePlace(sample.coordinate, timeZone: .autoupdatingCurrent)
            if place.forecastLocation != self.place?.forecastLocation { self.place = place }
            self.validUntil = sample.timestamp.addingTimeInterval(Self.freshness)
            self.nextAttempt = min(now.addingTimeInterval(10 * 60), self.validUntil)
            self.setStatus(.available)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.manager === manager, self.isRequesting else { return }
            self.isRequesting = false
            self.recordFailure(now: .now)
            if (error as? CLError)?.code == .denied { self.refreshIfNeeded() }
        }
    }

    private func recordFailure(now: Date) {
        nextAttempt = now.addingTimeInterval(60)
        setStatus(place == nil ? .unavailable : .available)
    }

    private func setStatus(_ status: Status) {
        if self.status != status { self.status = status }
    }

    static func isUsable(_ sample: CLLocation, now: Date) -> Bool {
        let age = now.timeIntervalSince(sample.timestamp)
        return (-5..<freshness).contains(age) && (0...25_000).contains(sample.horizontalAccuracy)
            && CLLocationCoordinate2DIsValid(sample.coordinate)
    }

    static func approximatePlace(_ coordinate: CLLocationCoordinate2D, timeZone: TimeZone) -> SavedPlace {
        SavedPlace(id: placeID, name: "Current Location", timeZoneID: timeZone.identifier,
                   latitude: (coordinate.latitude * 10).rounded() / 10,
                   longitude: (coordinate.longitude * 10).rounded() / 10)
    }
}
