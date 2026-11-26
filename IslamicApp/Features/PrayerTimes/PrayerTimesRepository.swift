//
//  PrayerTimesRepository.swift
//  Islamic Companion
//
//  Created by Minaya on 14/11/2026.
//

import Foundation

struct PrayerTimesRepository: PrayerTimesRepositoryProtocol {
    let service: any PrayerTimesServiceProtocol
    let cacheStore: any CacheStore

    func prayerTimes(
        dateComponents: DateComponents,
        coordinates: Coordinates,
        calculationMethod: PrayerCalculationMethod,
        madhab: MadhabOption,
        adjustment: PrayerAdjustment,
        city: City? = nil,
        timeZoneIdentifier: String? = nil
    ) -> AsyncStream<PrayerTimesRepositoryResult> {
        if calculationMethod == .qmiMinber {
            return minberPrayerTimes(dateComponents: dateComponents, coordinates: coordinates,
                                     madhab: madhab, adjustment: adjustment, city: city)
        }
        // A single calculated schedule drives UI, reminders and widgets. Never
        // replace it with a provider's subtly different presets or an old cache.
        if let zone = timeZoneIdentifier,
           let local = LocalPrayerTimesCalculator.calculate(dateComponents: dateComponents,
               coordinates: coordinates, calculationMethod: calculationMethod,
               madhab: madhab, adjustment: adjustment, timeZoneIdentifier: zone) {
            return AsyncStream { continuation in
                continuation.yield(PrayerTimesRepositoryResult(prayerTimes: local,
                    freshness: .calculated(fetchedAt: Date()), error: nil))
                continuation.finish()
            }
        }
        let key = Self.cacheKey(
            dateComponents: dateComponents,
            coordinates: coordinates,
            calculationMethod: calculationMethod,
            madhab: madhab,
            adjustment: adjustment,
            city: city
        )

        return AsyncStream { continuation in
            let task = Task {
                let cached = await cacheStore.value(for: key, as: PrayerTimes.self)
                if let cached {
                    continuation.yield(
                        PrayerTimesRepositoryResult(
                            prayerTimes: cached.value,
                            freshness: .cached(fetchedAt: cached.fetchedAt),
                            error: nil
                        )
                    )
                }

                do {
                    let fresh = try await service.fetchPrayerTimes(
                        dateComponents: dateComponents,
                        coordinates: coordinates,
                        calculationMethod: calculationMethod,
                        madhab: madhab,
                        adjustment: adjustment,
                        city: city
                    )
                    await cacheStore.save(fresh, for: key)
                    continuation.yield(
                        PrayerTimesRepositoryResult(prayerTimes: fresh, freshness: .fresh(fetchedAt: Date()), error: nil)
                    )
                } catch {
                    let networkError = (error as? NetworkError) ?? .transportError(error.localizedDescription)
                    if let cached {
                        continuation.yield(
                            PrayerTimesRepositoryResult(
                                prayerTimes: cached.value,
                                freshness: .cached(fetchedAt: cached.fetchedAt),
                                error: networkError
                            )
                        )
                    } else {
                        continuation.yield(
                            PrayerTimesRepositoryResult(prayerTimes: nil, freshness: .none, error: networkError)
                        )
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func savedMinberPrayerTimes(dateComponents: DateComponents, coordinates: Coordinates,
                               madhab: MadhabOption, adjustment: PrayerAdjustment,
                               city: City?) async -> PrayerTimes? {
        let key = Self.cacheKey(dateComponents: dateComponents, coordinates: coordinates,
                                calculationMethod: .qmiMinber, madhab: madhab,
                                adjustment: .zero, city: city)
        let saved = await cacheStore.value(for: key, as: PrayerTimes.self)
        return saved?.value.applyingManualAdjustments(adjustment)
    }

    /// Cache the published times independently of personal offsets. A settings
    /// change can then be applied locally, including after a provider outage.
    private func minberPrayerTimes(
        dateComponents: DateComponents, coordinates: Coordinates,
        madhab: MadhabOption, adjustment: PrayerAdjustment, city: City?
    ) -> AsyncStream<PrayerTimesRepositoryResult> {
        let key = Self.cacheKey(dateComponents: dateComponents, coordinates: coordinates,
                                calculationMethod: .qmiMinber, madhab: madhab,
                                adjustment: .zero, city: city)
        return AsyncStream { continuation in
            let task = Task {
                let cached = await cacheStore.value(for: key, as: PrayerTimes.self)
                if let cached {
                    continuation.yield(PrayerTimesRepositoryResult(
                        prayerTimes: cached.value.applyingManualAdjustments(adjustment),
                        freshness: .cached(fetchedAt: cached.fetchedAt), error: nil))
                    // Match the service's 15-minute refresh interval. Adjusting
                    // minutes does not itself require another network request.
                    if Date().timeIntervalSince(cached.fetchedAt) < 900 {
                        continuation.finish()
                        return
                    }
                }
                do {
                    let published = try await service.fetchPrayerTimes(
                        dateComponents: dateComponents, coordinates: coordinates,
                        calculationMethod: .qmiMinber, madhab: madhab,
                        adjustment: .zero, city: city)
                    guard !Task.isCancelled else { continuation.finish(); return }
                    await cacheStore.save(published, for: key)
                    continuation.yield(PrayerTimesRepositoryResult(
                        prayerTimes: published.applyingManualAdjustments(adjustment),
                        freshness: .fresh(fetchedAt: Date()), error: nil))
                } catch {
                    let error = (error as? NetworkError) ?? .transportError(error.localizedDescription)
                    continuation.yield(PrayerTimesRepositoryResult(
                        prayerTimes: cached?.value.applyingManualAdjustments(adjustment),
                        freshness: cached.map { .cached(fetchedAt: $0.fetchedAt) } ?? .none,
                        error: error))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Coordinates are rounded to 2 decimal places (~1.1km) so minor GPS
    /// jitter between launches still hits the same cache entry; combined
    /// with date/method/madhab/adjustment so any of those changing yields a
    /// distinct key, per the Phase 0 cache-key contract.
    static func cacheKey(
        dateComponents: DateComponents,
        coordinates: Coordinates,
        calculationMethod: PrayerCalculationMethod,
        madhab: MadhabOption,
        adjustment: PrayerAdjustment,
        city: City? = nil
    ) -> CacheKey {
        let rounded = coordinates.rounded(toDecimalPlaces: 2)
        let dateKey = "\(dateComponents.year ?? 0)-\(dateComponents.month ?? 0)-\(dateComponents.day ?? 0)"
        let adjustmentKey = PrayerName.allCases
            .map { String(adjustment.minutes(for: $0)) }
            .joined(separator: ",")
        var identifier = [
            dateKey,
            "\(rounded.latitude)",
            "\(rounded.longitude)",
            "\(calculationMethod.rawValue)",
            "\(madhab.rawValue)",
            adjustmentKey
        ].joined(separator: "_")
        if calculationMethod == .qmiMinber {
            identifier += "_minber_" + (city.map { $0.countryCode + "_" + MinberPrayerTimetable.normalized($0.name) } ?? "unresolved")
        }
        return CacheKey(namespace: "prayerTimes", identifier: identifier)
    }
}
