//
//  PrayerDateLocationHeader.swift
//  Islamic Companion
//
//  Created by Minaya on 14/11/2026.
//

import SwiftUI

struct PrayerDateLocationHeader: View {
    @Environment(\.timeZone) private var timeZone
    let cityName: String
    let gregorianDate: Date
    let hijriDate: HijriDate?
    let onDateTapped: () -> Void
    let onLocationTapped: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            Button(action: onLocationTapped) {
                Label(cityName, systemImage: "mappin.and.ellipse")
                    .font(.subheadline.weight(.medium))
            }

            Spacer()

            Button(action: onDateTapped) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(gregorianDisplayText)
                        .font(.subheadline)
                    if let hijriDate {
                        Text(hijriDisplayText(hijriDate))
                            .font(.caption)
                            .foregroundStyle(AppColor.textSecondary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var gregorianDisplayText: String {
        DateFormatterFactory.gregorianMediumDate(locale: LocalizationManager.locale, timeZone: timeZone)
            .string(from: gregorianDate)
    }

    private func hijriDisplayText(_ date: HijriDate) -> String {
        let monthName = String(localized: LocalizedKey.HijriMonthName.displayName(for: date.month))
        return String(localized: LocalizedKey.PrayerTimes.hijriDateLabel(day: date.day, month: monthName, year: date.year))
    }
}
