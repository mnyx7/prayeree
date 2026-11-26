//
//  PrayerTimesStore.swift
//  Islamic Companion
//
//  Created by Minaya on 14/11/2026.
//

import Foundation
import Observation

@Observable
@MainActor
final class PrayerTimesStore {
    struct State: Equatable, Sendable {
        var selectedDate: Date
        var prayerTimes: PrayerTimes?
        var nextPrayer: PrayerTime?
        var remainingCountdown: TimeInterval
        var loadingState: LoadingState
        var freshness: DataFreshness
        var lastUpdated: Date?
        var activeSheet: ActiveSheet?
        var errorMessage: String?
        var isRefreshing: Bool
        var citySearchQuery: String
        var citySearchResults: [City]
        var isSearchingCities: Bool
        var selectedCountryForCitySearch: Country?
    }

    enum ActiveSheet: Identifiable, Equatable, Sendable {
        case datePicker
        case citySelector
        case favoriteCities

        var id: Self { self }
    }

    enum Action: Sendable {
        case screenAppeared
        case appBecameActive
        case configurationChanged
        case refreshRequested
        case dateTapped
        case dateSelected(Date)
        case locationTapped
        case citySelected(City)
        case currentLocationRequested
        case locationResolved(Coordinates)
        case locationRequestFailed(String)
        case prayerDataLoaded(PrayerTimesRepositoryResult)
        case favoriteToggled(City)
        case favoriteCitiesReordered([City])
        case favoriteCitiesTapped
        case recentCitySelected(City)
        case countdownTicked(Date)
        case retryTapped
        case sheetDismissed
        case citySearchQueryChanged(String)
        case citySearchResultsLoaded([City])
        case countrySelectedForSearch(Country?)
    }

    private(set) var state: State
    private let appStore: AppStore
    private let repository: any PrayerTimesRepositoryProtocol
    private let locationManager: any LocationManaging
    private let preferencesStore: any PreferencesStore
    private let widgetPublisher: AppWidgetPublisher?
    private let now: @Sendable () -> Date

    private var lastLoadTrigger: RefreshTrigger?
    private var lastLoadDate: DateComponents?
    private var loadTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var locationErrorMessage: String?
    private var followsToday = true
    private var locationTask: Task<Void, Never>?
    private var locationGeneration = UUID()
    private var citySearchTask: Task<Void, Never>?

    private static let citySearchDebounce: Duration = .milliseconds(400)

    var prayerTimeZoneIdentifier: String {
        appStore.state.prayerTimeZoneIdentifier
    }

    var activeCityID: String? {
        if case .manual(_, let city) = locationSourceMode { return city.id }
        return nil
    }

    var isUsingMinber: Bool { appStore.state.calculationMethod == .qmiMinber }

    var hasManualAdjustments: Bool {
        PrayerName.allCases.contains { appStore.state.prayerAdjustment.minutes(for: $0) != 0 }
    }

    var selectedCity: City? { appStore.state.selectedCity }
    var favoriteCities: [City] { appStore.favoriteCities }
    var recentCities: [City] { appStore.recentCities }
    var selectedCountry: Country? { appStore.state.selectedCountry }
    var resolvedCoordinates: Coordinates? { appStore.state.resolvedCoordinates }
    var locationSourceMode: LocationSourceMode { appStore.state.locationSourceMode }

    /// Includes location so changes made in Settings refresh an already-visible screen.
    struct RefreshTrigger: Equatable {
        let calculationMethod: PrayerCalculationMethod
        let madhab: MadhabOption
        var adjustment: PrayerAdjustment
        let coordinates: Coordinates?
        let locationMode: LocationSourceMode
        let timetableCity: City?
    }

    var refreshTrigger: RefreshTrigger {
        RefreshTrigger(
            calculationMethod: appStore.state.calculationMethod,
            madhab: appStore.state.madhab,
            adjustment: appStore.state.prayerAdjustment,
            coordinates: resolvedCoordinates,
            locationMode: locationSourceMode,
            timetableCity: appStore.state.calculationMethod == .qmiMinber ? appStore.state.selectedCity : nil
        )
    }

    init(
        appStore: AppStore,
        repository: any PrayerTimesRepositoryProtocol,
        locationManager: any LocationManaging,
        preferencesStore: any PreferencesStore,
        now: @escaping @Sendable () -> Date = { Date() },
        widgetPublisher: AppWidgetPublisher? = nil
    ) {
        self.appStore = appStore
        self.repository = repository
        self.locationManager = locationManager
        self.preferencesStore = preferencesStore
        self.now = now
        self.widgetPublisher = widgetPublisher
        self.state = State(
            selectedDate: now(),
            prayerTimes: nil,
            nextPrayer: nil,
            remainingCountdown: 0,
            loadingState: .idle,
            freshness: .none,
            lastUpdated: nil,
            activeSheet: nil,
            errorMessage: nil,
            isRefreshing: false,
            citySearchQuery: "",
            citySearchResults: [],
            isSearchingCities: false,
            selectedCountryForCitySearch: nil
        )
    }

    func send(_ action: Action) {
        switch action {
        case .screenAppeared, .appBecameActive:
            startCountdownIfNeeded()
            if followsToday { state.selectedDate = now() }
            if resolvedCoordinates != nil, !applyMinberAdjustmentLocally(), !hasCurrentMinberTimetable { load() }
            if case .automatic = locationSourceMode { requestCurrentLocation() }

        case .configurationChanged:
            if applyMinberAdjustmentLocally() { return }
            if lastLoadTrigger != refreshTrigger {
                let modeChanged = lastLoadTrigger?.locationMode != locationSourceMode
                if modeChanged, case .manual = locationSourceMode {
                    locationTask?.cancel()
                    locationTask = nil
                    locationErrorMessage = nil
                }
                if followsToday { state.selectedDate = now() }
                load()
                if modeChanged, case .automatic = locationSourceMode { requestCurrentLocation() }
            }

        case .refreshRequested:
            load(forceRefreshIndicator: true)
            if case .automatic = locationSourceMode { requestCurrentLocation() }

        case .dateTapped:
            state.activeSheet = .datePicker

        case .dateSelected(let date):
            followsToday = prayerCalendar.isDate(date, inSameDayAs: now())
            state.selectedDate = date
            state.activeSheet = nil
            load()

        case .locationTapped:
            state.activeSheet = .citySelector

        case .citySelected(let city):
            locationErrorMessage = nil
            state.activeSheet = nil
            state.citySearchQuery = ""
            state.citySearchResults = []
            state.selectedCountryForCitySearch = nil
            if activeCityID == city.id {
                if !favoriteCities.contains(where: { $0.representsSameCity(as: city) }) { appStore.send(.favoriteCityToggled(city)) }
                return
            }
            locationTask?.cancel()
            locationTask = nil
            let country = Country(code: city.countryCode)
            appStore.send(.locationSourceModeChanged(.manual(country: country, city: city)))
            load()

        case .currentLocationRequested:
            appStore.send(.locationSourceModeChanged(.automatic))
            requestCurrentLocation()

        case .locationResolved(let coordinates):
            locationErrorMessage = nil
            appStore.send(.coordinatesResolved(coordinates))
            load()

        case .locationRequestFailed(let message):
            locationErrorMessage = message
            // Per spec section C: fall back to the last manual city rather
            // than blocking the screen, but only when we have nothing to show
            // yet — a failure on a later re-request shouldn't wipe an already
            // successfully-loaded screen.
            if state.prayerTimes == nil, let fallbackCity = appStore.state.selectedCity {
                state.errorMessage = message
                appStore.send(.coordinatesResolved(fallbackCity.coordinates))
                load()
            } else {
                state.errorMessage = message
                state.loadingState = .failed
            }

        case .prayerDataLoaded(let result):
            apply(result)

        case .favoriteToggled(let city):
            toggleFavorite(city)

        case .favoriteCitiesReordered(let cities):
            appStore.send(.favoriteCitiesReordered(cities))

        case .favoriteCitiesTapped:
            state.activeSheet = .favoriteCities

        case .recentCitySelected(let city):
            send(.citySelected(city))

        case .countdownTicked(let currentTime):
            updateCountdown(now: currentTime)

        case .retryTapped:
            load(forceRefreshIndicator: true)

        case .sheetDismissed:
            state.activeSheet = nil

        case .citySearchQueryChanged(let query):
            state.citySearchQuery = query
            searchCities(matching: query)

        case .citySearchResultsLoaded(let results):
            state.citySearchResults = results
            state.isSearchingCities = false

        case .countrySelectedForSearch(let country):
            state.selectedCountryForCitySearch = country
            state.citySearchQuery = ""
            state.citySearchResults = []
        }
    }

    private var hasCurrentMinberTimetable: Bool {
        isUsingMinber && state.prayerTimes != nil && lastLoadTrigger == refreshTrigger
            && lastLoadDate == prayerCalendar.dateComponents([.year, .month, .day], from: state.selectedDate)
    }

    /// Keep the displayed timetable when only personal offsets changed.
    /// Neither the provider nor its validation is involved in this operation.
    private func applyMinberAdjustmentLocally() -> Bool {
        guard let previous = lastLoadTrigger,
              previous.calculationMethod == .qmiMinber,
              lastLoadDate == prayerCalendar.dateComponents([.year, .month, .day], from: state.selectedDate),
              let times = state.prayerTimes else { return false }
        let current = refreshTrigger
        var adjustmentOnly = previous
        adjustmentOnly.adjustment = current.adjustment
        guard adjustmentOnly == current, previous.adjustment != current.adjustment else { return false }
        loadTask?.cancel()
        let delta = PrayerAdjustment(minutesByPrayer: Dictionary(uniqueKeysWithValues:
            PrayerName.allCases.map { ($0, current.adjustment.minutes(for: $0) - previous.adjustment.minutes(for: $0)) }))
        state.prayerTimes = times.applyingManualAdjustments(delta)
        lastLoadTrigger = current
        state.errorMessage = nil
        state.loadingState = .loaded
        state.isRefreshing = false
        if let adjusted = state.prayerTimes { widgetPublisher?.publishPrayerTimes(adjusted) }
        updateCountdown(now: now())
        return true
    }

    // MARK: - Loading

    private func load(forceRefreshIndicator: Bool = false) {
        loadTask?.cancel()
        guard let coordinates = resolvedCoordinates else {
            state.errorMessage = nil
            state.loadingState = .idle
            return
        }
        if forceRefreshIndicator { state.isRefreshing = true }
        if state.prayerTimes == nil { state.loadingState = .loading }
        state.errorMessage = locationErrorMessage

        let calendar = prayerCalendar
        let dateComponents = calendar.dateComponents([.year, .month, .day], from: state.selectedDate)
        if lastLoadTrigger != refreshTrigger || lastLoadDate != dateComponents {
            state.prayerTimes = nil
            state.nextPrayer = nil
            state.remainingCountdown = 0
            state.freshness = .none
            state.loadingState = .loading
        }
        lastLoadTrigger = refreshTrigger
        lastLoadDate = dateComponents
        let stream = repository.prayerTimes(
            dateComponents: dateComponents,
            coordinates: coordinates,
            calculationMethod: appStore.state.calculationMethod,
            madhab: appStore.state.madhab,
            adjustment: appStore.state.prayerAdjustment,
            city: appStore.state.selectedCity,
            timeZoneIdentifier: prayerTimeZoneIdentifier
        )
        loadTask = Task { [weak self] in
            for await result in stream {
                guard let self, !Task.isCancelled else { return }
                self.send(.prayerDataLoaded(result))
            }
        }
    }

    private func apply(_ result: PrayerTimesRepositoryResult) {
        state.isRefreshing = false
        if let prayerTimes = result.prayerTimes {
            widgetPublisher?.publishPrayerTimes(prayerTimes)
            state.prayerTimes = prayerTimes
            state.freshness = result.freshness
            state.lastUpdated = result.freshness.lastUpdated
            state.loadingState = .loaded
            state.errorMessage = locationErrorMessage
            updateCountdown(now: now())
        } else {
            state.loadingState = .failed
            state.errorMessage = message(for: result.error)
        }
    }

    private func message(for error: NetworkError?) -> String {
        if appStore.state.calculationMethod == .qmiMinber {
            switch error {
            case .invalidResponse?: return String(localized: LocalizedKey.Settings.minberUnavailable)
            case .decodingFailed?, .httpStatus(403)?, .httpStatus(429)?:
                return String(localized: LocalizedKey.PrayerTimes.minberLoadFailed)
            default: break
            }
        }
        switch error {
        case .none:
            return String(localized: LocalizedKey.Common.genericLoadError())
        case .invalidURL, .invalidResponse, .decodingFailed:
            return String(localized: LocalizedKey.PrayerTimes.errorLoadFailed)
        case .httpStatus:
            return String(localized: LocalizedKey.Common.serviceUnavailableError())
        case .transportError, .cancelled:
            return String(localized: LocalizedKey.Common.networkLoadError())
        }
    }

    // MARK: - Countdown

    private func startCountdownIfNeeded() {
        guard countdownTask == nil else { return }
        countdownTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                self.send(.countdownTicked(self.now()))
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func updateCountdown(now currentTime: Date) {
        guard let prayerTimes = state.prayerTimes else {
            state.nextPrayer = nil
            state.remainingCountdown = 0
            return
        }
        if let next = prayerTimes.nextPrayer(after: currentTime) {
            state.nextPrayer = next
            state.remainingCountdown = next.remaining(from: currentTime)
            return
        }
        state.nextPrayer = nil
        state.remainingCountdown = 0
        guard followsToday else { return }
        let calendar = prayerCalendar
        let today = calendar.startOfDay(for: currentTime)
        if calendar.startOfDay(for: state.selectedDate) < today {
            state.selectedDate = currentTime
            load()
        } else if calendar.isDate(state.selectedDate, inSameDayAs: currentTime),
                  let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) {
            state.selectedDate = tomorrow
            load()
        }
    }

    // MARK: - Location

    private var prayerCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: prayerTimeZoneIdentifier) ?? .current
        return calendar
    }

    private func requestCurrentLocation() {
        guard locationTask == nil else { return }
        let generation = UUID()
        locationGeneration = generation
        locationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.locationGeneration == generation { self.locationTask = nil }
            }
            await self.locationManager.requestWhenInUseAuthorization()
            do {
                let coordinates = try await self.locationManager.requestCurrentLocation()
                guard !Task.isCancelled, case .automatic = self.locationSourceMode else { return }
                self.send(.locationResolved(coordinates))
                if let city = try? await self.locationManager.reverseGeocodedCity(for: coordinates) {
                    guard !Task.isCancelled, case .automatic = self.locationSourceMode,
                          self.resolvedCoordinates == coordinates else { return }
                    self.appStore.send(.cityResolved(city))
                    self.load()
                }
            } catch {
                guard !Task.isCancelled, case .automatic = self.locationSourceMode else { return }
                self.send(.locationRequestFailed(self.message(forLocation: error)))
            }
        }
    }

    private func message(forLocation error: Error) -> String {
        switch error as? LocationError {
        case .permissionDenied:
            return String(localized: LocalizedKey.PrayerTimes.errorLocationDenied)
        case .permissionRestricted:
            return String(localized: LocalizedKey.PrayerTimes.errorLocationRestricted)
        case .locationUnavailable, .reverseGeocodingFailed, .citySearchFailed, .none:
            return String(localized: LocalizedKey.PrayerTimes.errorLocationUnavailable)
        }
    }

    private func searchCities(matching query: String) {
        citySearchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            state.citySearchResults = []
            state.isSearchingCities = false
            return
        }
        state.isSearchingCities = true
        let scopedQuery = state.selectedCountryForCitySearch.map { "\(trimmed), \($0.name)" } ?? trimmed
        citySearchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.citySearchDebounce)
            guard let self, !Task.isCancelled else { return }
            let results = (try? await self.locationManager.searchCities(matching: scopedQuery)) ?? []
            guard !Task.isCancelled else { return }
            self.send(.citySearchResultsLoaded(results))
        }
    }

    // MARK: - Favorites & Recents

    private func toggleFavorite(_ city: City) {
        appStore.send(.favoriteCityToggled(city))
    }
}
