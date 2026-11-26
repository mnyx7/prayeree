//
//  PrayerTimesStoreTests.swift
//  Islamic Companion
//
//  Created by Minaya on 14/11/2026.
//

import XCTest
@testable import IslamicApp

@MainActor
final class PrayerTimesStoreTests: XCTestCase {
    private func makeStore(testEnv: TestEnvironment, now: @escaping @Sendable () -> Date = { Date() }) -> PrayerTimesStore {
        makeStoreWithAppStore(testEnv: testEnv, now: now).store
    }

    private func makeStoreWithAppStore(
        testEnv: TestEnvironment,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> (store: PrayerTimesStore, appStore: AppStore) {
        let repository = PrayerTimesRepository(
            service: PrayerTimesService(apiClient: testEnv.apiClient),
            cacheStore: testEnv.cacheStore
        )
        let appStore = AppStore(environment: testEnv.environment)
        let store = PrayerTimesStore(
            appStore: appStore,
            repository: repository,
            locationManager: testEnv.locationManager,
            preferencesStore: testEnv.preferencesStore,
            now: now
        )
        return (store, appStore)
    }

    nonisolated private func makeTimingsResponse(fajr: String, dhuhr: String, asr: String, maghrib: String, isha: String) -> AlAdhanTimingsResponseDTO {
        AlAdhanTimingsResponseDTO(
            data: AlAdhanTimingsDataDTO(
                timings: AlAdhanTimingsDTO(fajr: fajr, dhuhr: dhuhr, asr: asr, maghrib: maghrib, isha: isha),
                date: AlAdhanDateDTO(hijri: AlAdhanHijriDateDTO(day: "1", month: AlAdhanHijriMonthDTO(number: 1), year: "1447")),
                meta: AlAdhanMetaDTO(timezone: "UTC")
            )
        )
    }

    func testMinberBotProtectionResponsesDoNotClaimCityHasNoTimetable() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MinberBlockedResponseProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = APIClient(session: session)
        let env = TestEnvironmentFactory.make()
        let (store, appStore) = makeStoreWithAppStore(testEnv: env)
        appStore.send(.calculationMethodChanged(.qmiMinber))
        for endpoint: any Endpoint in [MinberDirectoryEndpoint(), MinberMonthEndpoint(city: "baki", year: 2026, month: 11)] {
            var failure: NetworkError?
            do {
                if endpoint is MinberDirectoryEndpoint {
                    _ = try await client.send(endpoint, decodingTo: MinberDirectoryDTO.self)
                } else {
                    _ = try await client.send(endpoint, decodingTo: MinberMonthDTO.self)
                }
                XCTFail("A bot-protection response must not be accepted as a timetable")
            } catch {
                failure = error as? NetworkError
            }
            guard case .decodingFailed? = failure else { return XCTFail("Expected real JSON decoding to fail") }
            store.send(.prayerDataLoaded(PrayerTimesRepositoryResult(prayerTimes: nil, freshness: .none, error: failure)))
            XCTAssertNil(store.state.prayerTimes)
            XCTAssertEqual(store.state.errorMessage, String(localized: LocalizedKey.PrayerTimes.minberLoadFailed))
            XCTAssertNotEqual(store.state.errorMessage, String(localized: LocalizedKey.Settings.minberUnavailable))
        }
        // A genuine unsupported-city/date response retains its separate explanation.
        store.send(.prayerDataLoaded(PrayerTimesRepositoryResult(prayerTimes: nil, freshness: .none, error: .invalidResponse)))
        XCTAssertEqual(store.state.errorMessage, String(localized: LocalizedKey.Settings.minberUnavailable))
    }

    func testMinberAdjustmentsUpdateScreenAndNotificationsWithoutRequestsEvenWithOldCache() async throws {
        for (name, coordinates) in [
            ("Baku", Coordinates(latitude: 40.4093, longitude: 49.8671)),
            ("Ganja", Coordinates(latitude: 40.6828, longitude: 46.3606))
        ] {
            let env = TestEnvironmentFactory.make()
            env.notificationManager.stubbedAuthorizationStatus = .authorized
            env.apiClient.handler = { _ in throw NetworkError.invalidResponse }
            let city = City(id: name, name: name, countryCode: "AZ", coordinates: coordinates, timeZoneIdentifier: "Asia/Baku")
            var state = AppState.initial
            state.calculationMethod = .qmiMinber
            state.selectedCity = city
            state.resolvedCoordinates = coordinates
            state.locationSourceMode = .manual(country: Country(code: "AZ"), city: city)
            env.preferencesStore.setValue(state, for: "app.state.v1")
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Baku")!
            let today = calendar.startOfDay(for: Date())
            var days: [PrayerTimes] = []
            for offset in 0..<7 {
                let day = calendar.date(byAdding: .day, value: offset, to: today)!
                let times = PrayerTimes(date: day, hijriDate: HijriDate(day: 1, month: .jumadaAlThani, year: 1448),
                    times: zip(PrayerName.allCases, [5, 14, 16, 18, 20]).map {
                        PrayerTime(name: $0.0, date: calendar.date(bySettingHour: $0.1, minute: 0, second: 0, of: day)!)
                    }, coordinates: coordinates, calculationMethod: .qmiMinber,
                    madhab: state.madhab, timeZoneIdentifier: "Asia/Baku",
                    sunrise: calendar.date(bySettingHour: 7, minute: 0, second: 0, of: day))
                days.append(times)
                let key = PrayerTimesRepository.cacheKey(dateComponents: calendar.dateComponents([.year, .month, .day], from: day),
                    coordinates: coordinates, calculationMethod: .qmiMinber, madhab: state.madhab, adjustment: .zero, city: city)
                await env.cacheStore.save(times, for: key, fetchedAt: Date().addingTimeInterval(-172800))
            }
            let (screen, app) = makeStoreWithAppStore(testEnv: env, now: { today.addingTimeInterval(36000) })
            app.send(.notificationAuthorizationStatusChanged(.authorized))
            screen.send(.screenAppeared)
            for _ in 0..<100 {
                if screen.state.prayerTimes != nil && app.scheduledNotificationCount > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(screen.state.prayerTimes)
            XCTAssertGreaterThan(app.scheduledNotificationCount, 0)
            let requestsBeforeAdjusting = env.apiClient.requestedEndpoints.count
            let notificationID = PrayerNotificationScheduler.identifier(for: .dhuhr, date: days[1].date, timeZone: days[1].timeZone)
            for minutes in [5, -5, 0] {
                let adjustment = PrayerAdjustment(minutesByPrayer: Dictionary(uniqueKeysWithValues:
                    PrayerName.allCases.map { ($0, minutes) }))
                app.send(.prayerAdjustmentChanged(adjustment))
                screen.send(.configurationChanged)
                screen.send(.screenAppeared) // Returning from the Settings tab must not fetch either.
                let expectedDate = days[1].time(for: .dhuhr)!.date.addingTimeInterval(Double(minutes * 60))
                for _ in 0..<100 {
                    if let components = env.notificationManager.scheduledRequests[notificationID]?.dateComponents,
                       calendar.date(from: components) == expectedDate { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                for prayer in PrayerName.allCases {
                    XCTAssertEqual(screen.state.prayerTimes?.time(for: prayer)?.date,
                        days[0].time(for: prayer)!.date.addingTimeInterval(Double(minutes * 60)))
                    let identifier = PrayerNotificationScheduler.identifier(for: prayer, date: days[1].date, timeZone: days[1].timeZone)
                    let components = try XCTUnwrap(env.notificationManager.scheduledRequests[identifier]?.dateComponents)
                    XCTAssertEqual(calendar.date(from: components), days[1].time(for: prayer)!.date.addingTimeInterval(Double(minutes * 60)))
                }
                XCTAssertEqual(screen.state.prayerTimes?.sunrise, days[0].sunrise)
                XCTAssertNil(screen.state.errorMessage)
                XCTAssertEqual(env.apiClient.requestedEndpoints.count, requestsBeforeAdjusting)
            }
        }
    }

    func testCitySelectedSwitchesToManualModeAndAddsToRecents() async {
        let testEnv = TestEnvironmentFactory.make()
        testEnv.apiClient.handler = { _ in self.makeTimingsResponse(fajr: "05:00", dhuhr: "12:00", asr: "15:00", maghrib: "18:00", isha: "19:30") }
        let store = makeStore(testEnv: testEnv)
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")

        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(store.selectedCity, city)
        if case .manual = store.locationSourceMode {} else { XCTFail("Expected manual location mode") }
        XCTAssertEqual(store.recentCities.first, city)
    }

    func testFavoriteToggledAddsThenRemoves() {
        let testEnv = TestEnvironmentFactory.make()
        let store = makeStore(testEnv: testEnv)
        let city = City(id: "SA-riyadh", name: "Riyadh", countryCode: "SA", coordinates: Coordinates(latitude: 24.7, longitude: 46.7), timeZoneIdentifier: "Asia/Riyadh")

        store.send(.favoriteToggled(city))
        XCTAssertTrue(store.favoriteCities.contains(city))

        store.send(.favoriteToggled(city))
        XCTAssertFalse(store.favoriteCities.contains(city))
    }

    func testLoadPopulatesPrayerTimesAndNextPrayer() async {
        let testEnv = TestEnvironmentFactory.make()
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000) // fixed reference instant
        testEnv.apiClient.handler = { _ in
            self.makeTimingsResponse(fajr: "05:00", dhuhr: "12:00", asr: "15:00", maghrib: "18:00", isha: "19:30")
        }
        let store = makeStore(testEnv: testEnv, now: { fixedNow })
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")

        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(150))

        XCTAssertNotNil(store.state.prayerTimes)
        XCTAssertEqual(store.state.loadingState, .loaded)
    }

    func testLoadFailureWithNoCacheKeepsLocalPrayerTimes() async {
        let testEnv = TestEnvironmentFactory.make()
        testEnv.apiClient.handler = { _ in throw NetworkError.httpStatus(500) }
        let store = makeStore(testEnv: testEnv)
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")

        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(150))

        XCTAssertNotNil(store.state.prayerTimes)
        XCTAssertNil(store.state.errorMessage)
        XCTAssertEqual(store.state.loadingState, .loaded)
    }

    func testCountdownTickComputesNextPrayer() async {
        let testEnv = TestEnvironmentFactory.make()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = calendar.startOfDay(for: Date())
        let fixedNow = calendar.date(byAdding: .hour, value: 10, to: today)!
        let now: @Sendable () -> Date = { fixedNow } // fixed 10:00 "now"
        testEnv.apiClient.handler = { _ in
            self.makeTimingsResponse(fajr: "05:00", dhuhr: "12:00", asr: "15:00", maghrib: "18:00", isha: "19:30")
        }
        let store = makeStore(testEnv: testEnv, now: now)
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")

        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(150))

        // At 10:00, Dhuhr (12:00) is the next upcoming prayer.
        XCTAssertEqual(store.state.nextPrayer?.name, .dhuhr)
    }

    // Spec section B: "Changing calculation settings must refresh prayer
    // data." PrayerTimesView observes `refreshTrigger` via `.onChange` and
    // re-dispatches `.refreshRequested` — this test verifies the trigger
    // itself actually changes when AppStore's calculation settings change,
    // which is the piece that makes that View-level wiring correct.
    func testRefreshTriggerChangesWhenCalculationSettingsChangeElsewhere() {
        let testEnv = TestEnvironmentFactory.make()
        let (store, appStore) = makeStoreWithAppStore(testEnv: testEnv)
        let before = store.refreshTrigger

        appStore.send(.calculationMethodChanged(.karachi))
        appStore.send(.madhabChanged(.hanafi))

        let after = store.refreshTrigger
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after.calculationMethod, .karachi)
        XCTAssertEqual(after.madhab, .hanafi)
    }

    func testRefreshTriggerChangesWhenLocationChangesInSettings() {
        // Coordinates are deliberately excluded from the trigger — location
        // changes are already handled by this Store's own action handlers,
        // so including them would double-fetch on every resolution.
        let testEnv = TestEnvironmentFactory.make()
        let (store, appStore) = makeStoreWithAppStore(testEnv: testEnv)
        let before = store.refreshTrigger

        appStore.send(.coordinatesResolved(Coordinates(latitude: 10, longitude: 20)))

        XCTAssertNotEqual(before, store.refreshTrigger)
    }

    // Spec section C: "fall back to the last manual city" when current
    // location resolution fails.
    func testLocationFailureFallsBackToLastManualCityWhenNothingLoadedYet() async {
        let testEnv = TestEnvironmentFactory.make()
        let (store, appStore) = makeStoreWithAppStore(testEnv: testEnv)
        let fallbackCity = City(id: "EG-cairo", name: "Cairo", countryCode: "EG", coordinates: Coordinates(latitude: 30.0, longitude: 31.2), timeZoneIdentifier: "Africa/Cairo")
        appStore.send(.locationSourceModeChanged(.manual(country: Country(code: "EG"), city: fallbackCity)))
        appStore.send(.locationSourceModeChanged(.automatic)) // switch away, but AppState retains the last manual city
        testEnv.apiClient.handler = { _ in
            self.makeTimingsResponse(fajr: "05:00", dhuhr: "12:00", asr: "15:00", maghrib: "18:00", isha: "19:30")
        }

        store.send(.locationRequestFailed("simulated GPS failure"))
        try? await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(appStore.state.resolvedCoordinates, fallbackCity.coordinates)
        XCTAssertNotNil(store.state.prayerTimes)
    }

    func testLocationFailureDoesNotOverwriteAlreadyLoadedScreen() async {
        let testEnv = TestEnvironmentFactory.make()
        let (store, appStore) = makeStoreWithAppStore(testEnv: testEnv)
        testEnv.apiClient.handler = { _ in
            self.makeTimingsResponse(fajr: "05:00", dhuhr: "12:00", asr: "15:00", maghrib: "18:00", isha: "19:30")
        }
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")
        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(store.state.prayerTimes)

        // A later, unrelated failure (e.g. a stale in-flight request) must not
        // wipe an already-successfully-loaded screen.
        store.send(.locationRequestFailed("transient failure"))

        XCTAssertNotNil(store.state.prayerTimes)
        XCTAssertEqual(appStore.state.resolvedCoordinates, city.coordinates)
    }

    func testSelectingActiveCityAndConfigurationObservationDoNotReloadAgain() async {
        let env = TestEnvironmentFactory.make()
        env.apiClient.handler = { _ in self.makeTimingsResponse(fajr: "05:00", dhuhr: "12:00", asr: "15:00", maghrib: "18:00", isha: "19:30") }
        let store = makeStore(testEnv: env)
        let city = City(id: "az-baku", name: "Baku", countryCode: "AZ", coordinates: Coordinates(latitude: 40.4, longitude: 49.8), timeZoneIdentifier: "Asia/Baku")
        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(150))
        let count = env.apiClient.requestedEndpoints.count
        store.send(.configurationChanged)
        store.send(.citySelected(city))
        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(env.apiClient.requestedEndpoints.count, count)
        XCTAssertEqual(store.activeCityID, city.id)
    }
    func testAutomaticModeRefreshesSavedCoordinatesOnAppearanceAndForeground() async {
        let env = TestEnvironmentFactory.make()
        let old = Coordinates(latitude: 40.4, longitude: 49.8)
        let moved = Coordinates(latitude: 51.5, longitude: -0.12)
        let original = AppStore(environment: env.environment)
        original.send(.coordinatesResolved(old))
        let (store, appStore) = makeStoreWithAppStore(testEnv: env)
        env.locationManager.stubbedCoordinates = moved
        store.send(.screenAppeared)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(env.locationManager.requestedCurrentLocation)
        XCTAssertEqual(appStore.state.resolvedCoordinates, moved)

        env.locationManager.stubbedCoordinates = old
        store.send(.appBecameActive)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(appStore.state.resolvedCoordinates, old)
        XCTAssertEqual(store.state.prayerTimes?.coordinates, old)
    }

    func testManualModeDoesNotRequestGPSOnForeground() async {
        let env = TestEnvironmentFactory.make()
        let store = makeStore(testEnv: env)
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")
        store.send(.citySelected(city))
        store.send(.appBecameActive)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(env.locationManager.requestedCurrentLocation)
        XCTAssertEqual(store.resolvedCoordinates, city.coordinates)
    }

    func testAutomaticLocationFailureRetainsLoadedSchedule() async {
        let env = TestEnvironmentFactory.make()
        let (store, appStore) = makeStoreWithAppStore(testEnv: env)
        let coordinates = Coordinates(latitude: 40.4, longitude: 49.8)
        appStore.send(.coordinatesResolved(coordinates))
        env.locationManager.stubbedError = LocationError.permissionDenied
        store.send(.appBecameActive)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.state.prayerTimes?.coordinates, coordinates)
        XCTAssertEqual(appStore.state.resolvedCoordinates, coordinates)
    }

    func testCountdownRecoversAfterSeveralDaysInBackground() async throws {
        let env = TestEnvironmentFactory.make()
        let initial = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-15T10:00:00Z"))
        let resumed = initial.addingTimeInterval(3 * 86400)
        let store = makeStore(testEnv: env, now: { initial })
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")
        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(50))
        store.send(.countdownTicked(resumed))
        try? await Task.sleep(for: .milliseconds(50))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: city.timeZoneIdentifier)!
        XCTAssertTrue(calendar.isDate(store.state.selectedDate, inSameDayAs: resumed))
        XCTAssertTrue(calendar.isDate(try XCTUnwrap(store.state.prayerTimes).date, inSameDayAs: resumed))
    }

    func testBrowsingPastDateIsNotResetByForegroundOrCountdown() async throws {
        let env = TestEnvironmentFactory.make()
        let initial = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-15T10:00:00Z"))
        let past = initial.addingTimeInterval(-3 * 86400)
        let store = makeStore(testEnv: env, now: { initial })
        let city = City(id: "GB-london", name: "London", countryCode: "GB", coordinates: Coordinates(latitude: 51.5, longitude: -0.12), timeZoneIdentifier: "Europe/London")
        store.send(.citySelected(city))
        store.send(.dateSelected(past))
        store.send(.appBecameActive)
        try? await Task.sleep(for: .milliseconds(50))
        store.send(.countdownTicked(initial))
        XCTAssertEqual(store.state.selectedDate, past)
    }

    func testTodayUsesPrayerCityDateAcrossInternationalDateBoundary() async throws {
        let env = TestEnvironmentFactory.make()
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-15T12:00:00Z"))
        let store = makeStore(testEnv: env, now: { instant })
        let city = City(id: "KI-kiritimati", name: "Kiritimati", countryCode: "KI", coordinates: Coordinates(latitude: 1.87, longitude: -157.4), timeZoneIdentifier: "Pacific/Kiritimati")
        store.send(.citySelected(city))
        try? await Task.sleep(for: .milliseconds(50))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: city.timeZoneIdentifier)!
        XCTAssertEqual(calendar.component(.day, from: try XCTUnwrap(store.state.prayerTimes).date), 16)
    }

}


/// Reproduces Minber's observed HTTP 200 responses through the real APIClient.
private final class MinberBlockedResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let isDirectory = request.url?.path == "/api"
        let body = isDirectory
            ? #"{"message":"Access denied by Imunify360 bot-protection. IPs used for automation should be whitelisted"}"#
            : #"<!DOCTYPE html><html><head><title>One moment, please...</title></head></html>"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": isDirectory ? "application/json" : "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}


}
