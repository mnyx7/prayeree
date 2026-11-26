# TestFlight readiness review

## Follow-up — 26 November 2026

The four code findings below are historical and have now been addressed:

- Automatic mode refreshes GPS on appearance, foreground, and pull-to-refresh. Cancelled or outdated lookups cannot replace a manual selection. A failed refresh retains the available schedule with a visible location error; a new fix clears stale city labels before reverse geocoding.
- Calculated methods use one authoritative on-device schedule for the screen, widgets, and reminders. Minber remains a published timetable. AlAdhan is a fallback when on-device calculation is unavailable. Scheduling and date display use the prayer location's timezone.
- Foreground/day rollover restores the current location's date while preserving intentionally browsed dates.
- Quran metadata starts with the saved app language and reloads on changes, including existing readers and widget preferences. The selected translation is preserved.

The current iOS Release build succeeds, and all 183 simulator tests pass with zero failures. Regression coverage includes saved-location refresh, manual mode, permission failure, multiple days in the background, browsed dates, international date boundaries, matching prayer/sunrise reminders and widgets, and Quran language changes.

The content-rights, original icon, distribution validation, store metadata, and physical-device checks listed below still require separate completion. The localization checker also reports missing Arabic/Azerbaijani/Russian app-name entries and Azerbaijani/Russian entries for two Minber labels; this is separate from the Quran metadata language fix.

The original 17 November review follows for context.

Reviewed 17 November 2026 against the current working tree, including uncommitted changes. No application code was changed or uploaded during this review.

Verdict: the app builds and its existing tests pass, but fix the prayer correctness issues and complete the distribution/content checks below before inviting external testers. This is a source and build review, not a guarantee of Apple approval or a complete physical-device/UI audit.

## Verified

- iPhone 17 Pro simulator: 164 unit tests passed, zero failures.
- Generic iOS Release archive with signing disabled: succeeded.
- Signed Release archive: succeeded for the app and widget using the existing Apple Development identity and development provisioning profiles. App Store distribution export/validation remains unverified.
- Built app has the expected location permission description, app icon, URL scheme, iOS 17 minimum, and all four iPad orientations.
- App and widget versions match: 1.0.0, build 1. Both privacy manifests are present in the archived bundles; both use the same App Group identifier.
- The privacy and support website URLs embedded in Settings returned HTTP 200 without credentials.
- No production fatalError/try! or obvious placeholder API credentials were found in the source scan. API endpoints use HTTPS.
- One test-only compiler warning concerns a non-Sendable clock closure in PrayerTimesStoreTests. No compiler warnings appeared in the unsigned Release archive log.

## Code findings

### High: automatic location can retain the previous location after travel

`Features/PrayerTimes/PrayerTimesStore.swift:152` loads immediately whenever saved coordinates exist. It requests GPS only if coordinates are absent. AppStore persists those coordinates, while its appLaunched action only publishes widgets and refreshes notification permission. Consequently, relaunching in automatic mode can continue showing and scheduling the old city's prayers until the user explicitly requests current location. Pull-to-refresh also only reloads the saved coordinates.

Refresh GPS when automatic mode becomes active/on foreground, while retaining saved data as a clearly identified fallback. Cover travel/relaunch and permission denial in regression tests.

### High: displayed prayer times and reminders have separate sources of truth

`App/AppStore.swift:297` returns on-device Adhan calculations before consulting the repository for every supported calculated method. Meanwhile, `Features/PrayerTimes/PrayerTimesRepository.swift:55` replaces screen data with AlAdhan results. There is no reconciliation of scheduled reminders after that response. Differences in provider presets, rounding, or high-latitude handling can therefore make reminders disagree with the displayed schedule. Sunrise has the same split. Minber uses the repository in both paths.

Use one authoritative schedule for the screen, widgets, and reminders, with an explicit offline fallback policy. Test deliberately different local/remote results rather than assuming they always agree.

### Medium: the date can become stale after backgrounding

`Features/PrayerTimes/PrayerTimesStore.swift:355` advances only when selectedDate is today according to the device calendar. If the app is suspended before its evening rollover and resumed the next day, selectedDate is yesterday, so the countdown cannot advance. There is no foreground action that resets the prayer screen's date. The same guard and date extraction use the device timezone rather than the selected prayer city's timezone.

Track whether the user is following today or intentionally browsing a date, and refresh the current prayer-location date on foreground/day changes. Test overnight suspension and cities across the date boundary.

### Medium: Quran metadata language ignores the in-app language preference

`Features/Quran/QuranStore.swift:93` captures Locale.current once at construction. RootTabView does not pass LocalizationManager.locale, and changing the picker does not rebuild/update that store. Quran metadata requests and widget preference publications can therefore continue using the device language. Core LocalizedKey resources already carry the selected locale, including notification strings; those are not the problem.

Make the Quran content language respond to the saved preference and invalidate relevant requests. Some new Settings/About/reader labels also remain English-only. Verify Arabic/RTL, Russian, and Azerbaijani on device.

## Before external TestFlight review

1. Replace the launcher icon with original artwork. README records the current icon as rendered from SF Symbols moon.stars, and the inspected asset matches that design. Apple's Xcode agreement section 2.10 restricts system images and substantially/confusingly similar images in icons/logos: https://images.apple.com/legal/sla/docs/xcode.pdf
2. Confirm Quran provider access and selected translation rights. The current unauthenticated legacy endpoint implementation is not evidence of provider approval. Quran Foundation's current terms also require publicly reachable Privacy Policy and Terms of Use; the project has privacy/support documents but no application Terms of Use found. Review these requirements against the intended integration: https://api-docs.quran.com/legal/developer-terms/
3. Resolve Minber usage permission/terms for redistribution, daily caching, widgets, attribution, and rate limits, or omit this optional source from the distributed beta. The repository explicitly records that no confirmation is available. This is an unresolved provider question, not a demonstrated Apple rejection.
4. Review the actual policy and provider data practices, then complete applicable App Store Connect/TestFlight privacy and export-compliance answers. Public policy/support URLs are reachable, so hosting those URLs is already done. Audit the final archive privacy report; merely bundling manifests does not validate every declaration.
5. Validate/export for App Store Connect distribution with the paid developer account and matching App Group provisioning. The development-signed archive produced here does not establish distribution signing or upload acceptance. Increment build 1 if that number has already been uploaded.
6. Fill TestFlight beta description, feedback email, reviewer contact, and What to Test. Full public store screenshots/listing polish can wait for the public release. Apple's beta information guidance: https://developer.apple.com/help/app-store-connect/test-a-beta-version/provide-test-information/

## Physical-device checks still required

- First install, location denied/allowed/approximate, permission recovery, and automatic location after travel.
- Prayer and sunrise alerts foreground/background/terminated, settings changes, midnight, and timezone changes; compare delivered times against the displayed schedule.
- Qibla bearing and calibration on a real compass-equipped device.
- Minber supported/unsupported cities, unavailable dates, offline behavior, and switching sources.
- Quran longest surah, translation changes, copy/share, favorites, reading restoration, and widget links.
- iPad rotation, large Dynamic Type, VoiceOver, light/dark, and Arabic/RTL.

Known beta limitations that can be documented: prayer/sunrise reminders and prayer widget data cover seven days and require reopening to replenish; Quran text requires connectivity; notification audio is the system default rather than a bundled adhan recording.

## Local verification artifacts

- Test results: `/tmp/prayeree-readiness-tests.xcresult`
- Test log: `/tmp/prayeree-readiness-tests.log`
- Unsigned archive: `/tmp/prayeree-readiness.xcarchive`
- Development-signed archive: `/tmp/prayeree-readiness-signed.xcarchive`
- Archive logs: `/tmp/prayeree-readiness-archive.log`, `/tmp/prayeree-readiness-signing.log`

Temporary artifacts may be removed by the operating system. No upload, TestFlight submission, or publication was performed.
