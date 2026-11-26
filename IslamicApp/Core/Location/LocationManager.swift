//
//  LocationManager.swift
//  Islamic Companion
//
//  Created by Minaya on 14/11/2026.
//

import CoreLocation

@MainActor
final class LocationManager: NSObject, LocationManaging {
    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()

    private var authorizationContinuations: [CheckedContinuation<Void, Never>] = []
    private var locationContinuations: [UUID: CheckedContinuation<Coordinates, Error>] = [:]
    private var locationTimeout: Task<Void, Never>?
    private var recentLocation: CLLocation?

    var authorizationStatus: CLAuthorizationStatus {
        manager.authorizationStatus
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func requestWhenInUseAuthorization() async {
        guard authorizationStatus == .notDetermined else { return }
        await withCheckedContinuation { continuation in
            let shouldRequest = authorizationContinuations.isEmpty
            authorizationContinuations.append(continuation)
            if shouldRequest { manager.requestWhenInUseAuthorization() }
        }
    }

    func requestCurrentLocation() async throws -> Coordinates {
        await requestWhenInUseAuthorization()
        switch authorizationStatus {
        case .denied: throw LocationError.permissionDenied
        case .restricted: throw LocationError.permissionRestricted
        case .authorizedAlways, .authorizedWhenInUse: break
        default: throw LocationError.locationUnavailable
        }
        try Task.checkCancellation()
        // Share a short-lived fix across prayer times, Settings, and Qibla.
        if let location = recentLocation ?? manager.location,
           Self.isUsableRecentLocation(location) {
            return Coordinates(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let shouldRequest = locationContinuations.isEmpty
                locationContinuations[id] = continuation
                if shouldRequest {
                    manager.requestLocation()
                    locationTimeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        self?.finishLocation(.failure(LocationError.locationUnavailable))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.locationContinuations.removeValue(forKey: id)?.resume(throwing: CancellationError())
                if self?.locationContinuations.isEmpty == true {
                    self?.manager.stopUpdatingLocation()
                    self?.locationTimeout?.cancel()
                }
            }
        }
    }

    static func isUsableRecentLocation(_ location: CLLocation, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(location.timestamp)
        return age >= 0 && age <= 60 && location.horizontalAccuracy >= 0
            && location.horizontalAccuracy <= 100
            && CLLocationCoordinate2DIsValid(location.coordinate)
    }

    private func finishLocation(_ result: Result<Coordinates, Error>) {
        locationTimeout?.cancel()
        locationTimeout = nil
        let continuations = locationContinuations.values
        locationContinuations.removeAll()
        for continuation in continuations { continuation.resume(with: result) }
    }

    func reverseGeocodedCity(for coordinates: Coordinates) async throws -> City? {
        let location = CLLocation(latitude: coordinates.latitude, longitude: coordinates.longitude)
        let placemarks = try? await geocoder.reverseGeocodeLocation(location, preferredLocale: LocalizationManager.locale)
        guard let placemark = placemarks?.first else {
            throw LocationError.reverseGeocodingFailed
        }
        guard let city = Self.city(from: placemark, coordinates: coordinates) else { return nil }
        return try await localizedCity(city, locale: LocalizationManager.locale)
    }

    func searchCities(matching query: String) async throws -> [City] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        guard let placemarks = try? await geocoder.geocodeAddressString(query, in: nil, preferredLocale: LocalizationManager.locale) else {
            throw LocationError.citySearchFailed
        }
        let locale = LocalizationManager.locale
        var cities: [City] = []
        for placemark in placemarks {
            guard let location = placemark.location,
                  let city = Self.city(from: placemark, coordinates: Coordinates(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)) else { continue }
            cities.append(try await localizedCity(city, locale: locale))
        }
        return City.removingDuplicates(cities)
    }

    func localizedCity(_ city: City, locale: Locale) async throws -> City {
        if city.canonicalPlaceID != nil, city.localizedNames?[locale.identifier] != nil { return city }
        // A separate geocoder avoids cancelling the user's in-progress search.
        let resolver = CLGeocoder()
        let location = CLLocation(latitude: city.coordinates.latitude, longitude: city.coordinates.longitude)
        let canonical: String
        if let existing = city.canonicalPlaceID {
            canonical = existing
        } else {
            guard let place = try await resolver.reverseGeocodeLocation(location, preferredLocale: Locale(identifier: "en_US")).first,
                  let locality = place.locality ?? place.administrativeArea,
                  let country = place.isoCountryCode,
                  country.uppercased() == city.countryCode.uppercased() else { throw LocationError.reverseGeocodingFailed }
            // Country + administrative areas distinguish cities sharing a name.
            canonical = [country, place.administrativeArea ?? "", place.subAdministrativeArea ?? "", locality]
                .map { $0.lowercased() }.joined(separator: "|")
        }
        try Task.checkCancellation()
        guard let place = try await resolver.reverseGeocodeLocation(location, preferredLocale: locale).first,
              let name = place.locality ?? place.administrativeArea,
              place.isoCountryCode?.uppercased() == city.countryCode.uppercased() else { throw LocationError.reverseGeocodingFailed }
        var names = city.localizedNames ?? [:]
        names[locale.identifier] = name
        return City(id: canonical, name: name, countryCode: city.countryCode,
                    coordinates: city.coordinates, timeZoneIdentifier: city.timeZoneIdentifier,
                    canonicalPlaceID: canonical, localizedNames: names)
    }

    private static func city(from placemark: CLPlacemark, coordinates: Coordinates) -> City? {
        guard let cityName = placemark.locality ?? placemark.administrativeArea,
              let countryCode = placemark.isoCountryCode else {
            return nil
        }
        let timeZoneIdentifier = placemark.timeZone?.identifier ?? TimeZone.current.identifier
        let slug = City(id: "", name: cityName, countryCode: countryCode, coordinates: coordinates, timeZoneIdentifier: timeZoneIdentifier).placeKey
        return City(
            id: slug,
            name: cityName,
            countryCode: countryCode,
            coordinates: coordinates,
            timeZoneIdentifier: timeZoneIdentifier
        )
    }
}

extension LocationManager: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.manager.authorizationStatus != .notDetermined else { return }
            let continuations = self.authorizationContinuations
            self.authorizationContinuations.removeAll()
            for continuation in continuations { continuation.resume() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last(where: { $0.horizontalAccuracy >= 0 && CLLocationCoordinate2DIsValid($0.coordinate) }) else { return }
        let coordinates = Coordinates(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        Task { @MainActor in
            self.recentLocation = location
            self.finishLocation(.success(coordinates))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.finishLocation(.failure(LocationError.locationUnavailable))
        }
    }
}
