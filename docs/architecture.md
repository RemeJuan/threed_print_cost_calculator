# Architecture

## Current state management pattern

- Primary state management: Riverpod 3 (`riverpod`, `flutter_riverpod`, `hooks_riverpod` in `pubspec.yaml`).
- App root creates a `ProviderScope` in `lib/main.dart` and overrides infrastructure providers for `SharedPreferences` and `Database`.
- Feature state mostly uses `NotifierProvider` + `Notifier`, for example:
  - `lib/calculator/provider/calculator_notifier.dart`
  - `lib/history/provider/history_paged_notifier.dart`
  - `lib/purchases/premium_state_notifier.dart`
  - `lib/settings/providers/printers_notifier.dart`
  - `lib/settings/providers/materials_notifier.dart`
- Simple UI filters use lightweight providers such as `StateProvider` in `lib/materials/providers/materials_providers.dart`.
- Stream-backed persistence readers are exposed through `StreamProvider`, for example `materialsStreamProvider` and `settingsStreamProvider`.
- UI shell uses hooks-based widgets (`HookConsumerWidget` in `lib/app/app_page.dart`) for page controller and effect wiring.
- `bloc` remains in repo for bootstrap logging (`lib/bootstrap.dart`), but feature state flow is Riverpod-led rather than Bloc/Cubit-led.

## Bootstrap sequence

- `lib/main.dart` initializes app services in a fixed order: orientation lock, Firebase, RevenueCat (`Purchases.configure(...)`), Localizely, `SharedPreferences`, secure storage preload, Sembast DB, then best-effort Sentry init.
- `main()` no longer waits on Sentry. It runs `_runApp()` first, then starts `initSentry()` as background work so monitoring never blocks launch.
- Firebase Analytics collection enablement and Firebase App Check activation now run in a one-shot post-first-frame helper so launch does not wait on either call.
- Sentry release/dist are always set in `lib/core/monitoring/sentry_monitoring.dart`. Explicit `FLUTTER_BUILD_NAME` / `FLUTTER_BUILD_NUMBER` dart-defines remain authoritative; missing defines now use runtime `PackageInfo` metadata, with the existing `dev` identity as safe fallback. This groups events by installed app version/build when Codemagic environment exports are not passed as dart-defines. Metadata lookup is best-effort; initialization remains guarded so monitoring cannot block startup.
- On iOS debug builds, `configureSentryOptions()` disables native auto-init to avoid early `sentry_flutter` native channel failures during startup.
- Startup migrations from `lib/startup.dart` are deferred until after the first frame, so they no longer block launch. Each migration step is guarded by a persisted `SharedPreferences` version key and only reruns when its version changes.
- That order matters for downstream code: SharedPreferences-backed test overrides, secure-storage init, premium-local key migration, deferred Sembast migrations, premium gating in `lib/app/app_page.dart`, `PremiumStateNotifier` / `premiumStateProvider`, `RevenueCatPurchasesGateway.watchPremiumState()` / `fetchPremiumState()`, and `paywall_presenter` all assume those dependencies exist first.

## Data persistence approach

- Local persistence uses Sembast (`pubspec.yaml`, `lib/database/`).
- `lib/database/database.dart` conditionally exports platform-specific storage implementations.
- Core app dependencies injected through providers in `lib/shared/providers/app_providers.dart`:
  - `sharedPreferencesProvider`
  - `databaseProvider`
  - `appRefreshProvider`
- Repositories under `lib/database/repositories/` own record read/write and mapping:
  - `history_repository.dart`
  - `materials_repository.dart`
  - `settings_repository.dart`
  - `printers_repository.dart`
  - `calculator_preferences_repository.dart`
- Settings persist in the Sembast main store via `lib/database/repositories/settings_repository.dart`.
- Materials, printers, and history use named stores keyed by `DBName` enums/helpers in `lib/database/`.
- Material IDs are stable Sembast record keys: repository creates generate a new key only from an empty model ID, and edits require a matching existing key. CSV upsert and backup restore use separate identity-preserving paths; rekeying or merging requires explicit reference migration.
- Batch quote labour inputs live in batch state (setup minutes) and item state (per-unit minutes); saved history snapshots preserve those inputs and the calculated labour breakdown. Missing labour keys in older snapshots read as zero without recomputing their stored totals. CSV/XLSX use distinct labour columns; their existing Setup Fee denotes fixed Additional cost, not setup labour time.
- Startup migrations run in `lib/startup.dart` after first frame; current startup work rebuilds printer/history indexes and migrates legacy history material data.
- History search postings retain the original Sembast key type. History search rebuild migration v2 replaces populated legacy string-key postings without changing persisted history record keys; repository paging deduplicates by typed key identity.
- `SharedPreferences` stores lighter app flags and non-premium preferences; premium overrides and quota-sensitive counters live in `PremiumLocalStore`.
- `PremiumLocalStore.write` and `PremiumLocalStore.delete` throw `StateError` when SharedPreferences persistence fails; callers must handle those failures.
- Android Auto Backup rules currently include the app-private root for cloud and device transfer. Keep them unchanged until a destructive backup/restore test verifies which persisted data must survive; classify databases, preferences, secure values, and rebuildable files before narrowing scope.

## Premium gating approach

- RevenueCat Flutter SDK and UI are pinned together to 12.0.0. This requires Flutter 3.41 / Dart 3.11 or newer, Android API 24 or newer, and Swift Package Manager for iOS/macOS (CocoaPods support was removed). The app already uses SPM and Android `minSdkVersion 24`. Leaving `entitlementVerificationMode` unset uses the native informational default. See the [upstream changelog](https://github.com/RevenueCat/purchases-flutter/blob/main/CHANGELOG.md).
- RevenueCat configured in `lib/main.dart` through `Purchases.configure(...)` before app bootstrap.
- Premium state source of truth lives in `lib/purchases/premium_state_notifier.dart`.
- `premiumStateProvider` subscribes to `RevenueCatPurchasesGateway.watchPremiumState()` and fetches initial state through `fetchPremiumState()`.
- `PremiumAccessPolicy` centralizes promo visibility and feature/quota access decisions; `premiumAccessPolicyProvider` is the UI/service gate.
- `premiumLocalStoreProvider` exposes encrypted local storage for premium/quota-sensitive keys. Secure-store preload/write/delete failures are reported through Flutter error reporting but should not abort app startup.
- Local test override path exists in `PremiumStateNotifier` using `PremiumLocalStore` and `lib/shared/test_tools/test_data_service.dart`.
- Expired local test overrides fall back to gateway-backed access immediately. Cleanup failures are logged without an unhandled asynchronous error; cleanup retries on a later provider rebuild, not continuously, and disposal suppresses refresh/logging from the pending cleanup.
- App shell gating happens in `lib/app/app_page.dart`:
  - Materials tab opens for all users; free tier enforcement happens through policy quota limits.
  - History tab visibility depends on `PremiumAccessPolicy` (free users see active limited history, not a teaser).
- Printer management (settings) and calculator printer selection are both free-tier accessible, gated by a single `policy.printers()` gate. Free users are capped at 2 printers via `policy.canCreatePrinter(...)`. No separate `printersList()` gate exists.
- Paywall entry points are centralized in `lib/purchases/paywall_presenter.dart`, which pushes the app-owned `PaywallScreen` through `appNavigatorKey` (defined in `lib/shared/providers/app_providers.dart`) instead of the hosted RevenueCat paywall UI.
- Mobile Settings exposes RevenueCat Customer Center through `CustomerCenterPresenter`. It is available to free and premium users independently of the app-owned paywall; Customer Center remains native and owns store-formatted billing prices. On successful return, Settings refreshes RevenueCat-backed premium state. Cancellation or refund-request actions do not locally revoke access.
- Android premium-sensitive flows trigger Play Integrity shadow evaluation around purchase and restore via native token request in `android/app/src/main/kotlin/com/threed_print_calculator/MainActivity.kt` and Firebase callable decode in `functions/src/index.ts`. Service-level evaluations currently coalesce globally while a request is in flight; native token requests never overlap; quota throttling only suppresses repeat native requests.
- `lib/core/integrity/` normalizes verdicts, tags Sentry with `play_integrity.*`, and keeps fallback behavior fail-open for infrastructure errors.
- Commerce authority sits with Billing/RevenueCat. Play Integrity is shadow/telemetry-only for purchase and restore; verdicts, throttles, in-flight states, and unauthenticated errors do not block commerce. Basic calculator access remains available on risky or unknown verdicts.

## Structured logging approach

- `AppLogger` (`lib/core/logging/app_logger.dart`) centralizes logging with levels (`debug`, `info`, `warn`, `error`), categories (`db`, `provider`, `ui`, `migration`, `billing`), optional context maps, and error/stackTrace fields.
- Default sink is `DebugPrintAppLogSink`; tests can override via `appLogSinkProvider` to capture events.
- Replaces bare `debugPrint` calls across the codebase. Currently adopted in:
  - `HistoryPagedNotifier`, `HistorySearchIndexHelpers`, `PrinterIndexHelpers` — history index/migration paths; search and printer postings retain typed Sembast keys, with v2 rebuild migrations for legacy stringified postings
  - `PremiumStateNotifier` — premium fetch error path
  - `BatchQuoteSaveService` — batch quote save failure path
  - `openUrl` (help support) and `openAppStoreForPlatform` (update checker) — URL launch failure fallback

## Localization rules

- ARB source of truth: `lib/l10n/intl_*.arb`.
- Generated API: `lib/l10n/app_localizations.dart` and `lib/l10n/app_localizations_*.dart`.
- Config: `l10n.yaml` points `arb-dir` to `lib/l10n`, template file to `intl_en.arb`, and output class to `AppLocalizations`.
- `MaterialApp` wires localization through `AppLocalizations.localizationsDelegates`, `material_ui.GlobalMaterialLocalizations.delegates`, and `AppLocalizations.supportedLocales` in `lib/app/app.dart`. The separate `material_ui` delegates cover its Material and Cupertino widgets in non-English locales; Flutter's generated framework delegates do not supply those packages' localization types.
- Do not edit generated localization files directly.
- `l10n.yaml` adds a generated-file header suppressing `deprecated_member_use` while Flutter 3.50's localization template still references deprecated SDK delegates. Remove the header when the upstream generator migrates to the replacement packages; handwritten code remains checked.
- After ARB changes, run `fvm flutter gen-l10n` or project codegen workflow.
- App is currency-agnostic: no currency symbols in user-facing output, except store-formatted values rendered inside RevenueCat's native Customer Center billing UI.

## Shared UI system

- Shared surface, control, and input primitives now live under `lib/shared/widgets/` and `lib/shared/theme.dart`.
- Shared spacing/radius layout tokens live in `lib/shared/app_ui_tokens.dart`.
- `AppSurfaceCard` owns grouped-card styling for accordions, settings panels, support surfaces, and batch summary cards.
- `AppExpansionCard` is the reusable expansion shell for support FAQs and batch review/summary cards.
- `AppSearchBar` is the reusable search field used by history and materials.
- `AppPrimaryButton`, `AppSecondaryButton`, and `AppTertiaryButton` centralize button treatment across the app.
- `AppFilterChip` centralizes selected/unselected chip treatment for batch/material filtering.
- `StockStatusBadge` centralizes stock-state badge treatment instead of ad-hoc badge styling.
- Input styling is theme-driven and underlined; `LIGHT_BLUE` remains the focus/accent color for active fields, labels, and icons.
- Search/header shells should reuse shared spacing rhythm from `kAppSearchSectionPadding` rather than feature-local padding literals.
- Prefer semantic color tokens from `lib/shared/app_colors.dart` (`TEXT_*`, `ICON_*`, `STATUS_*`, `BORDER_*`, overlay tokens) over direct `Colors.*` or raw `Color(...)` values.
- Interface settings summary text is derived upstream from `InterfaceSettingsModel.isDefaultView` / `isCustomView`; leaf widgets should not re-create fallback models.

## Testing conventions

- Main lower-level test roots: `test/`, `integration_test/`, `patrol_test/`.
- Widget tests should use `test/helpers/helpers.dart`.
- Integration tests should use `integration_test/helpers/integration_test_harness.dart`.
- Patrol helpers live under `patrol_test/helpers/`.
- Migration coverage anchor: `test/main_migration_test.dart`.
- Current local verify order from `AGENTS.md`:
  1. `fvm flutter analyze`
  2. `make flutter_test`
- If generated code or localization sources changed, run `make flutter_generate` before analyze/tests.
- `TESTING.md` keeps current test pyramid: unit + widget heavy, two Patrol release-gate journeys, optional legacy `integration_test` sweep.

## CI and release notes

- Dependency maintenance (2026-10-17): Firebase Core 5 / Analytics 13 / App Check 0.5 / Functions 7 use Firebase Android BoM 35 and Apple SDK 13. Android already meets the required API 24 minimum; App Check startup uses `providerAndroid: AndroidPlayIntegrityProvider()`.
- Flutter is pinned to 3.50.0 in `.fvmrc`, with iOS deployment target 15.6. iOS plugin dependencies use Swift Package Manager; the generated local Flutter package and resolved Swift packages are wired through `ios/Runner.xcodeproj`. CocoaPods integration is removed. Android uses AGP 9.1.1, Gradle 9.3.1, and Kotlin 2.4.0. Keep `android.builtInKotlin=false` and `android.newDsl=false` until a separate [built-in Kotlin migration](https://docs.flutter.dev/release/breaking-changes/migrate-to-built-in-kotlin/for-app-developers) validates compatible plugins and an Android build.
- The Android build's Kotlin compatibility check still flags `patrol` and `purchases_ui_flutter` after the RevenueCat 12 dependency refresh. Recheck these plugins when revisiting built-in Kotlin.
- Sentry Flutter is on 10.x, using Swift Package Manager on iOS. Check Android minimum device support before releasing changes that raise the required API level.

- GitHub Actions:
  - `.github/workflows/main.yaml`: checkout, `flutter pub get`, `flutter build web`, deploy `build/web` to `gh-pages`.
  - `.github/workflows/maintenance.yaml`: biweekly maintenance issue assigned to Copilot agent; runbook includes analyze, tests, upgrade, and patch version bump.
  - `.github/workflows/unused-code-audit.yml`: manually triggered, advisory unused-code scan; publishes Markdown to workflow summary.
- Codemagic release/publish pipeline lives in `codemagic.yaml`:
  - `android_release`, `ios_release`
  - `android_patch`, `ios_patch`
  - `patrol` Firebase Test Lab workflow
- Releases use FVM-managed Flutter plus Shorebird for releases/patches.
- Codemagic Shorebird release workflows still request Flutter 3.44.1 while `.fvmrc` selects 3.50.0; align them only after confirming Shorebird supports 3.50.0 and testing a signed iOS release. A patch always uses its original release's Flutter version.
- `shorebird.yaml` stores Shorebird app configuration.
- Current version source: `pubspec.yaml`.
- Version bump helpers referenced in repo docs: `make bump_fix`, `make bump_feat`, `make bump_build`.
- Android store release notes use `fastlane/metadata/android/<locale>/changelogs/default.txt` per locale, not per-version files.

# Unused-code audit

Install locally with `fvm dart pub global activate detect_unused_code 3.3.0`, then run `make unused_code_audit`. Initial audit reported 8 dead classes, 7 potentially unused packages, and 25 assets. After individually verified cleanup (see `docs/inbox/2026-10-18_unused-code-audit-review.md`), the report shows 0 dead classes, 3 tooling-only packages, and 7 configuration/build assets; keep those false positives. Findings exit with status 1 and are advisory. The audit does not delete files automatically and is not a pull-request gate.
