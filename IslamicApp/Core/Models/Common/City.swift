//
//  City.swift
//  Islamic Companion
//
//  Created by Minaya on 14/11/2026.
//

import Foundation

struct City: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Persisted identifier; compare places using `representsSameCity(as:)`.
    /// Legacy IDs are migrated to the provider’s canonical place key on refresh.
    let id: String
    let name: String
    let countryCode: String
    let coordinates: Coordinates
    let timeZoneIdentifier: String
    var canonicalPlaceID: String? = nil
    var localizedNames: [String: String]? = nil
    /// Names returned by geocoders can vary by language and spelling.
    var placeKey: String {
        let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        let folded = latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let slug = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "-")
        let canonical = countryCode.uppercased() == "AZ" && (["baku", "baki", "bakı", "baky"].contains(slug) || name == "باكو") ? "baku" : slug
        return "\(countryCode.uppercased())-\(canonical)"
    }

    func representsSameCity(as other: City) -> Bool {
        guard countryCode.uppercased() == other.countryCode.uppercased() else { return false }
        if let first = canonicalPlaceID, let second = other.canonicalPlaceID { return first == second }
        // Keep namesakes in different parts of the same country separate.
        return (id == other.id || placeKey == other.placeKey)
            && abs(coordinates.latitude - other.coordinates.latitude) < 0.005
            && abs(coordinates.longitude - other.coordinates.longitude) < 0.005
    }

    /// Provider matching must not depend on the currently displayed language.
    var lookupName: String { canonicalPlaceID?.components(separatedBy: "|").last ?? name }

    var displayName: String { displayName(for: LocalizationManager.locale) }

    func displayName(for locale: Locale) -> String {
        localizedNames?[locale.identifier] ?? name
    }

    func applyingLabels(from localized: City) -> City {
        var names = localizedNames ?? [:]
        names.merge(localized.localizedNames ?? [:]) { _, new in new }
        return City(id: localized.id, name: localized.name, countryCode: countryCode,
                    coordinates: coordinates, timeZoneIdentifier: timeZoneIdentifier,
                    canonicalPlaceID: localized.canonicalPlaceID, localizedNames: names)
    }

    static func removingDuplicates(_ cities: [City]) -> [City] {
        cities.reduce(into: []) { result, city in
            if !result.contains(where: { $0.representsSameCity(as: city) }) {
                result.append(city)
            }
        }
    }
}
