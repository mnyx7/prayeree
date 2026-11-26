//
//  AppStoreTests.swift
//  Islamic Companion
//
//  Created by Minaya on 14/11/2026.
//

import XCTest
@testable import IslamicApp

@MainActor
final class AppStoreTests: XCTestCase {
    func testLegacyTranslatedCitiesAreMergedAndStayMerged() {
        let testEnv = TestEnvironmentFactory.make()
        let english = City(id: "az-baku", name: "Baku", countryCode: "AZ", coordinates: Coordinates(latitude: 40.4093, longitude: 49.8671), timeZoneIdentifier: "Asia/Baku")
        let russian = City(id: "az-баку", name: "Баку", countryCode: "AZ", coordinates: Coordinates(latitude: 40.4100, longitude: 49.8680), timeZoneIdentifier: "Asia/Baku")
        let azerbaijani = City(id: "az-bakı", name: "Bakı", countryCode: "AZ", coordinates: english.coordinates, timeZoneIdentifier: "Asia/Baku")
        testEnv.preferencesStore.setValue([english, russian], for: "prayerTimes.favoriteCities")
        testEnv.preferencesStore.setValue([russian, english], for: "prayerTimes.recentCities")
        let store = AppStore(environment: testEnv.environment)
        XCTAssertEqual(store.favoriteCities, [english])
        XCTAssertEqual(store.recentCities, [russian])
        store.send(.locationSourceModeChanged(.manual(country: Country(code: "AZ"), city: azerbaijani)))
        XCTAssertEqual(store.favoriteCities.count, 1)
        XCTAssertEqual(store.recentCities, [azerbaijani])
        let relaunched = AppStore(environment: testEnv.environment)
        XCTAssertEqual(relaunched.favoriteCities.count, 1)
        XCTAssertEqual(relaunched.recentCities.count, 1)
        store.send(.favoriteCityToggled(russian))
        XCTAssertTrue(store.favoriteCities.isEmpty)
    }

    func testCityMatchingKeepsCountriesAndDistantNamesakesSeparate() {
        let first = City(id: "first", name: "Baku", countryCode: "AZ", coordinates: Coordinates(latitude: 40.4, longitude: 49.8), timeZoneIdentifier: "Asia/Baku")
        let foreign = City(id: "foreign", name: "Baku", countryCode: "GB", coordinates: first.coordinates, timeZoneIdentifier: "UTC")
        let distant = City(id: "distant", name: "Baku", countryCode: "AZ", coordinates: Coordinates(latitude: 42, longitude: 49.8), timeZoneIdentifier: "Asia/Baku")
        XCTAssertFalse(first.representsSameCity(as: foreign))
        XCTAssertFalse(first.representsSameCity(as: distant))
    }

    func testSavedTranslatedCitiesMigrateToCanonicalPlaceWithoutChangingLocation() async {
        let testEnv = TestEnvironmentFactory.make()
        let coordinates = Coordinates(latitude: 48.137, longitude: 11.575)
        let english = City(id: "de-munich", name: "Munich", countryCode: "DE", coordinates: coordinates, timeZoneIdentifier: "Europe/Berlin")
        let german = City(id: "de-munchen", name: "München", countryCode: "DE", coordinates: coordinates, timeZoneIdentifier: "Europe/Berlin")
        testEnv.preferencesStore.setValue([english, german], for: "prayerTimes.favoriteCities")
        testEnv.preferencesStore.setValue([german, english], for: "prayerTimes.recentCities")
        testEnv.locationManager.localize = { city, locale in
            City(id: "DE|Bavaria|Munich", name: "Munich", countryCode: city.countryCode,
                 coordinates: city.coordinates, timeZoneIdentifier: city.timeZoneIdentifier,
                 canonicalPlaceID: "DE|Bavaria|Munich", localizedNames: [locale.identifier: "Munich"])
        }
        let store = AppStore(environment: testEnv.environment)
        store.send(.locationSourceModeChanged(.manual(country: Country(code: "DE"), city: german)))
        await store.refreshCityNames()?.value
        XCTAssertEqual(store.favoriteCities.count, 1)
        XCTAssertEqual(store.recentCities.count, 1)
        XCTAssertEqual(store.state.selectedCity?.canonicalPlaceID, "DE|Bavaria|Munich")
        XCTAssertEqual(store.state.resolvedCoordinates, coordinates)
        if case .manual(_, let city) = store.state.locationSourceMode {
            XCTAssertEqual(city.id, store.favoriteCities.first?.id)
        } else { XCTFail("Manual location must be preserved") }
        let reloaded = AppStore(environment: testEnv.environment)
        XCTAssertEqual(reloaded.favoriteCities.count, 1)
    }

    func testFailedCityLocalizationPreservesSavedCities() async {
        let testEnv = TestEnvironmentFactory.make()
        let city = City(id: "legacy", name: "München", countryCode: "DE", coordinates: Coordinates(latitude: 48.137, longitude: 11.575), timeZoneIdentifier: "Europe/Berlin")
        testEnv.preferencesStore.setValue([city], for: "prayerTimes.favoriteCities")
        testEnv.locationManager.stubbedError = LocationError.reverseGeocodingFailed
        let store = AppStore(environment: testEnv.environment)
        await store.refreshCityNames()?.value
        XCTAssertEqual(store.favoriteCities, [city])
    }

    func testCachedCityNamesSupportEveryAppLanguageAndSurvivePersistence() throws {
        let names = ["en": "Munich", "ru": "Мюнхен", "az": "Münhen", "ar": "ميونخ"]
        let city = City(id: "DE|Bavaria|Munich", name: "Munich", countryCode: "DE", coordinates: Coordinates(latitude: 48.137, longitude: 11.575), timeZoneIdentifier: "Europe/Berlin", canonicalPlaceID: "DE|Bavaria|Munich", localizedNames: names)
        let decoded = try JSONDecoder().decode(City.self, from: JSONEncoder().encode(city))
        for (language, expected) in names {
            XCTAssertEqual(decoded.displayName(for: Locale(identifier: language)), expected)
            XCTAssertEqual(decoded.lookupName, "Munich")
        }
        let legacy = City(id: "legacy", name: "München", countryCode: "DE", coordinates: Coordinates(latitude: 48.14, longitude: 11.58), timeZoneIdentifier: "Europe/Berlin")
        let relabeled = legacy.applyingLabels(from: decoded)
        XCTAssertEqual(relabeled.coordinates, legacy.coordinates)
        XCTAssertEqual(relabeled.timeZoneIdentifier, legacy.timeZoneIdentifier)
        XCTAssertEqual(relabeled.canonicalPlaceID, decoded.canonicalPlaceID)
        let legacyJSON = "{\"id\":\"legacy\",\"name\":\"Munich\",\"countryCode\":\"DE\",\"coordinates\":{\"latitude\":48.137,\"longitude\":11.575},\"timeZoneIdentifier\":\"Europe/Berlin\"}"
        XCTAssertNil(try JSONDecoder().decode(City.self, from: Data(legacyJSON.utf8)).canonicalPlaceID)
    }

    func testCityRemovedDuringLocalizationIsNotRestored() async {
        let testEnv = TestEnvironmentFactory.make()
        let city = City(id: "legacy", name: "München", countryCode: "DE", coordinates: Coordinates(latitude: 48.137, longitude: 11.575), timeZoneIdentifier: "Europe/Berlin")
        testEnv.preferencesStore.setValue([city], for: "prayerTimes.favoriteCities")
        let store = AppStore(environment: testEnv.environment)
        testEnv.locationManager.localize = { value, _ in
            store.send(.favoriteCityToggled(value))
            return value
        }
        await store.refreshCityNames()?.value
        XCTAssertTrue(store.favoriteCities.isEmpty)
        testEnv.locationManager.localize = nil
    }

    func testAppearanceModeChangedUpdatesStateImmediately() {
        let testEnv = TestEnvironmentFactory.make()
        let store = AppStore(environment: testEnv.environment)

        store.send(.appearanceModeChanged(.dark))

        XCTAssertEqual(store.state.appearanceMode, .dark)
    }

    func testAppearanceModePersistsAcrossStoreInstances() {
        let testEnv = TestEnvironmentFactory.make()
        let firstStore = AppStore(environment: testEnv.environment)
        firstStore.send(.appearanceModeChanged(.dark))

        // A second AppStore reading the same PreferencesStore should pick up
        // the persisted value rather than falling back to `.initial`.
        let secondStore = AppStore(environment: testEnv.environment)

        XCTAssertEqual(secondStore.state.appearanceMode, .dark)
    }

    func testCalculationSettingsPersistAcrossStoreInstances() {
        let testEnv = TestEnvironmentFactory.make()
        let firstStore = AppStore(environment: testEnv.environment)
        firstStore.send(.calculationMethodChanged(.karachi))
        firstStore.send(.madhabChanged(.hanafi))

        let secondStore = AppStore(environment: testEnv.environment)

        XCTAssertEqual(secondStore.state.calculationMethod, .karachi)
        XCTAssertEqual(secondStore.state.madhab, .hanafi)
    }

    func testNotificationAuthorizationStatusIsNeverPersisted() {
        let testEnv = TestEnvironmentFactory.make()
        let firstStore = AppStore(environment: testEnv.environment)
        firstStore.send(.notificationAuthorizationStatusChanged(.authorized))
        XCTAssertEqual(firstStore.state.notificationAuthorizationStatus, .authorized)

        // A fresh launch always re-queries the OS rather than trusting a
        // cached value that could have gone stale in system Settings.
        let secondStore = AppStore(environment: testEnv.environment)

        XCTAssertEqual(secondStore.state.notificationAuthorizationStatus, .notDetermined)
    }

    func testLocationSourceModeChangedToManualUpdatesCityCountryAndCoordinates() {
        let testEnv = TestEnvironmentFactory.make()
        let store = AppStore(environment: testEnv.environment)
        let city = City(id: "JP-tokyo", name: "Tokyo", countryCode: "JP", coordinates: Coordinates(latitude: 35.6, longitude: 139.6), timeZoneIdentifier: "Asia/Tokyo")
        let country = Country(code: "JP")

        store.send(.locationSourceModeChanged(.manual(country: country, city: city)))

        XCTAssertEqual(store.state.selectedCity, city)
        XCTAssertEqual(store.state.selectedCountry, country)
        XCTAssertEqual(store.state.resolvedCoordinates, city.coordinates)
        XCTAssertEqual(store.state.locationSourceMode, .manual(country: country, city: city))
    }

    func testLocationSourceModeChangedToAutomaticDoesNotClearExistingCoordinates() {
        let testEnv = TestEnvironmentFactory.make()
        let store = AppStore(environment: testEnv.environment)
        let city = City(id: "JP-tokyo", name: "Tokyo", countryCode: "JP", coordinates: Coordinates(latitude: 35.6, longitude: 139.6), timeZoneIdentifier: "Asia/Tokyo")
        store.send(.locationSourceModeChanged(.manual(country: Country(code: "JP"), city: city)))

        store.send(.locationSourceModeChanged(.automatic))

        XCTAssertEqual(store.state.locationSourceMode, .automatic)
        // Coordinates are only replaced once a fresh GPS fix resolves
        // (.coordinatesResolved), not wiped out just by switching modes.
        XCTAssertEqual(store.state.resolvedCoordinates, city.coordinates)
    }

    func testCoordinatesResolvedUpdatesState() {
        let testEnv = TestEnvironmentFactory.make()
        let store = AppStore(environment: testEnv.environment)
        let coordinates = Coordinates(latitude: 1.35, longitude: 103.8)

        store.send(.coordinatesResolved(coordinates))

        XCTAssertEqual(store.state.resolvedCoordinates, coordinates)
    }

    func testFavoritesAreSharedAcrossSettingsAndPrayerTimesAndPersisted() {
        let env = TestEnvironmentFactory.make()
        let app = AppStore(environment: env.environment)
        let settings = SettingsStore(appStore: app, preferencesStore: env.preferencesStore,
            notificationManager: env.notificationManager, locationManager: env.locationManager)
        let prayers = PrayerTimesStore(appStore: app,
            repository: PrayerTimesRepository(service: PrayerTimesService(apiClient: env.apiClient), cacheStore: env.cacheStore),
            locationManager: env.locationManager, preferencesStore: env.preferencesStore)
        let city = City(id: "az-baku", name: "Baku", countryCode: "AZ",
            coordinates: Coordinates(latitude: 40.4093, longitude: 49.8671), timeZoneIdentifier: "Asia/Baku")
        settings.send(.citySelected(city))
        settings.send(.citySelected(city))
        XCTAssertEqual(prayers.favoriteCities, [city])
        XCTAssertEqual(prayers.selectedCity, city)
        XCTAssertEqual(AppStore(environment: env.environment).favoriteCities, [city])
        prayers.send(.favoriteToggled(city))
        XCTAssertTrue(settings.favoriteCities.isEmpty)
        XCTAssertTrue(AppStore(environment: env.environment).favoriteCities.isEmpty)
    }

    func testReorderFavoritesPersistsAndRejectsUnrelatedCities() {
        let env = TestEnvironmentFactory.make()
        let app = AppStore(environment: env.environment)
        let a = City(id: "a", name: "A", countryCode: "AZ", coordinates: Coordinates(latitude: 40, longitude: 49), timeZoneIdentifier: "Asia/Baku")
        let b = City(id: "b", name: "B", countryCode: "AZ", coordinates: Coordinates(latitude: 41, longitude: 49), timeZoneIdentifier: "Asia/Baku")
        app.send(.favoriteCityToggled(a))
        app.send(.favoriteCityToggled(b))
        app.send(.favoriteCitiesReordered([b, a]))
        XCTAssertEqual(AppStore(environment: env.environment).favoriteCities, [b, a])
        app.send(.favoriteCitiesReordered([a, a]))
        XCTAssertEqual(app.favoriteCities, [b, a])
    }

    func testProvisionalAuthorizationSchedulesPrayerRemindersWithoutNetwork() async {
        let env = TestEnvironmentFactory.make()
        let app = AppStore(environment: env.environment)
        app.send(.coordinatesResolved(Coordinates(latitude: 40.4093, longitude: 49.8671)))
        app.send(.notificationAuthorizationStatusChanged(.provisional))
        try? await Task.sleep(for: .milliseconds(200))
        let prayers = env.notificationManager.scheduledIdentifiers.filter { $0.hasPrefix("prayer.") }
        XCTAssertGreaterThan(prayers.count, 25)
        XCTAssertLessThanOrEqual(prayers.count, 35)
        XCTAssertTrue(env.apiClient.requestedEndpoints.isEmpty)
    }

    func testForegroundRefreshRechecksChangedNotificationPermission() async {
        let env = TestEnvironmentFactory.make()
        let app = AppStore(environment: env.environment)
        env.preferencesStore.setValue(true, for: SettingsStore.quranNotificationKey)
        env.notificationManager.stubbedAuthorizationStatus = .authorized
        app.send(.appLaunched)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(app.state.notificationAuthorizationStatus, .authorized)
        XCTAssertTrue(env.notificationManager.scheduledIdentifiers.contains("quran.dailyAyah"))
    }

    func testWidgetSnapshotsRoundTripAndAvoidDuplicateWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WidgetTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let shared = WidgetFileStore(directory: directory)
        let reading = WidgetReadingSnapshot(surahNumber: 2, surahName: "Al-Baqarah", ayahNumber: 25, versesCount: 286)
        XCTAssertTrue(shared.write(reading, named: "reading"))
        XCTAssertFalse(shared.write(reading, named: "reading"))
        XCTAssertTrue(shared.write(WidgetQuranPreferences(), named: "quranPreferences"))
        XCTAssertEqual(shared.read("reading", as: WidgetReadingSnapshot.self), reading)
        XCTAssertEqual(try XCTUnwrap(shared.read("quranPreferences", as: WidgetQuranPreferences.self)).translationID, 20)
    }

    func testMissingAppGroupFailsGracefully() {
        let shared = WidgetFileStore(directory: nil)
        XCTAssertNil(shared.read("reading", as: WidgetReadingSnapshot.self))
        XCTAssertFalse(shared.write(WidgetQuranPreferences(), named: "quranPreferences"))
    }

    func testWidgetPrayerForecastUsesSelectedCityAndContainsSevenDays() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WidgetPrayers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let shared = WidgetFileStore(directory: directory)
        let publisher = AppWidgetPublisher(store: shared, reload: { _ in })
        var state = AppState.initial
        let city = City(id: "az-baku", name: "Baku", countryCode: "AZ", coordinates: Coordinates(latitude: 40.4093, longitude: 49.8671), timeZoneIdentifier: "Asia/Baku")
        state.selectedCity = city
        state.locationSourceMode = .manual(country: Country(code: "AZ"), city: city)
        state.resolvedCoordinates = city.coordinates
        publisher.publishPrayers(state: state)
        let snapshot = try XCTUnwrap(shared.read("prayers", as: WidgetPrayerSnapshot.self))
        XCTAssertEqual(snapshot.cityName, "Baku")
        XCTAssertEqual(snapshot.timeZoneIdentifier, "Asia/Baku")
        XCTAssertEqual(snapshot.days.count, 7)
        XCTAssertEqual(snapshot.days.flatMap(\.prayers).count, 35)
        let first = try XCTUnwrap(snapshot.days.first?.prayers.first)
        XCTAssertNotEqual(snapshot.nextPrayer(after: first.date)?.date, first.date)
        let last = try XCTUnwrap(snapshot.days.last?.prayers.last)
        XCTAssertNil(snapshot.nextPrayer(after: last.date))
        XCTAssertTrue(snapshot.timelineDates(from: first.date.addingTimeInterval(-60)).contains(snapshot.days[1].date), "The medium widget must switch schedules at midnight")
    }

    func testDailyWidgetNeverTreatsYesterdayOrAnotherTranslationAsToday() {
        let date = Date()
        let prefs = WidgetQuranPreferences()
        let value = WidgetAyahSnapshot(dayKey: CompanionWidgets.dayKey(date), surahNumber: 1, ayahNumber: 1, arabicText: "آية", translation: nil, preferences: prefs)
        XCTAssertTrue(value.isCurrent(at: date, preferences: prefs))
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: date)!
        XCTAssertFalse(value.isCurrent(at: tomorrow, preferences: prefs))
        XCTAssertFalse(value.isCurrent(at: date, preferences: WidgetQuranPreferences(translationID: 85, translationName: "Other", languageCode: "en")))
    }

    func testWidgetRoutesRoundTripAndRejectUntrustedOrInvalidURLs() {
        let routes: [WidgetRoute] = [.prayerTimes, .quran, .continueReading, .dailyAyah(surah: 2, ayah: 120)]
        for route in routes { XCTAssertEqual(WidgetRoute(url: route.url), route) }
        XCTAssertNil(WidgetRoute(url: URL(string: "https://continue-reading")!))
        XCTAssertNil(WidgetRoute(url: URL(string: "prayeree://unknown")!))
        XCTAssertNil(WidgetRoute(url: URL(string: "prayeree://daily-ayah?surah=999&ayah=1")!))
        XCTAssertNil(WidgetRoute(url: URL(string: "prayeree://daily-ayah?surah=1&ayah=-1")!))
    }

    func testReadingWidgetPublishesProgressImmediately() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WidgetReading-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let shared = WidgetFileStore(directory: directory)
        let publisher = AppWidgetPublisher(store: shared, reload: { _ in })
        let env = TestEnvironmentFactory.make()
        let quran = QuranStore(repository: QuranRepository(service: QuranService(apiClient: env.apiClient), cacheStore: env.cacheStore), preferencesStore: env.preferencesStore, widgetPublisher: publisher)
        let surah = Surah(id: 2, arabicName: "البقرة", transliteratedName: "Al-Baqarah", englishTranslatedName: "The Cow", versesCount: 286, revelationPlace: .madinah)
        quran.makeReaderStore(for: surah).send(.readingPositionChanged(120))
        let snapshot = try XCTUnwrap(shared.read("reading", as: WidgetReadingSnapshot.self))
        XCTAssertEqual(snapshot.surahName, "Al-Baqarah")
        XCTAssertEqual(snapshot.ayahNumber, 120)
        XCTAssertEqual(snapshot.progress, 120.0 / 286, accuracy: 0.001)
        quran.send(.widgetContinueReadingRequested)
        XCTAssertEqual(quran.state.readerRequest?.ayahNumberInSurah, 120)
        quran.send(.readerRequestHandled)
        XCTAssertNil(quran.state.readerRequest)
    }

    func testDailyWidgetFileStoreSavesReferencesButRejectsVerseText() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WidgetReference-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let shared = WidgetFileStore(directory: directory)
        let reference = WidgetAyahSnapshot(dayKey: CompanionWidgets.dayKey(Date()), surahNumber: 1, ayahNumber: 1, arabicText: "", translation: nil, preferences: WidgetQuranPreferences())
        XCTAssertTrue(shared.write(reference, named: "dailyAyah"))
        let verse = WidgetAyahSnapshot(dayKey: reference.dayKey, surahNumber: 1, ayahNumber: 1, arabicText: "آية", translation: nil, preferences: WidgetQuranPreferences())
        XCTAssertFalse(shared.write(verse, named: "dailyAyah"))
        XCTAssertEqual(shared.read("dailyAyah", as: WidgetAyahSnapshot.self), reference)
    }

    func testLegacyWidgetVerseTextIsPurgedOnRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WidgetLegacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("dailyAyah.json")
        let verse = WidgetAyahSnapshot(dayKey: CompanionWidgets.dayKey(Date()), surahNumber: 1, ayahNumber: 1, arabicText: "آية", translation: nil, preferences: WidgetQuranPreferences())
        try JSONEncoder().encode(verse).write(to: url)
        XCTAssertNil(WidgetFileStore(directory: directory).read("dailyAyah", as: WidgetAyahSnapshot.self))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testScreenScheduleMatchesPrayerAndSunriseRemindersAndWidgetAcrossTimezones() async throws {
        let env = TestEnvironmentFactory.make()
        let app = AppStore(environment: env.environment)
        let city = City(id: "KI-kiritimati", name: "Kiritimati", countryCode: "KI",
            coordinates: Coordinates(latitude: 1.87, longitude: -157.4), timeZoneIdentifier: "Pacific/Kiritimati")
        var preference = PrayerNotificationPreference.allEnabled
        preference.isSunriseEnabled = true
        env.preferencesStore.setValue(preference, for: SettingsStore.prayerNotificationKey)
        app.send(.locationSourceModeChanged(.manual(country: Country(code: "KI"), city: city)))
        app.send(.notificationAuthorizationStatusChanged(.authorized))
        try? await Task.sleep(for: .milliseconds(150))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: city.timeZoneIdentifier)!
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())))
        let repository = PrayerTimesRepository(service: PrayerTimesService(apiClient: env.apiClient), cacheStore: env.cacheStore)
        var screen: PrayerTimes?
        for await result in repository.prayerTimes(dateComponents: calendar.dateComponents([.year, .month, .day], from: tomorrow),
            coordinates: city.coordinates, calculationMethod: app.state.calculationMethod,
            madhab: app.state.madhab, adjustment: app.state.prayerAdjustment, city: city,
            timeZoneIdentifier: city.timeZoneIdentifier) { screen = result.prayerTimes }
        let schedule = try XCTUnwrap(screen)
        for prayer in schedule.times {
            let id = PrayerNotificationScheduler.identifier(for: prayer.name, date: tomorrow, timeZone: calendar.timeZone)
            let request = try XCTUnwrap(env.notificationManager.scheduledRequests[id])
            let date = try XCTUnwrap(calendar.date(from: request.dateComponents))
            XCTAssertEqual(Int(date.timeIntervalSince1970 / 60), Int(prayer.date.timeIntervalSince1970 / 60))
            XCTAssertEqual(request.dateComponents.timeZone, calendar.timeZone)
        }
        let sunriseID = PrayerNotificationScheduler.sunriseIdentifier(for: tomorrow, timeZone: calendar.timeZone)
        let sunrise = try XCTUnwrap(env.notificationManager.scheduledRequests[sunriseID])
        XCTAssertEqual(Int(try XCTUnwrap(calendar.date(from: sunrise.dateComponents)).timeIntervalSince1970 / 60),
                       Int(try XCTUnwrap(schedule.sunrise).timeIntervalSince1970 / 60))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = WidgetFileStore(directory: directory)
        AppWidgetPublisher(store: files, reload: { _ in }).publishPrayers(state: app.state)
        let widget = try XCTUnwrap(files.read("prayers", as: WidgetPrayerSnapshot.self))
        XCTAssertEqual(widget.prayers(on: tomorrow).map(\.date), schedule.times.map(\.date))
        XCTAssertTrue(env.apiClient.requestedEndpoints.isEmpty)
    }

}
