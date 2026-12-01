# Onboarding system and OnboardingKit

Read when changing onboarding, scene delegates, or the OnboardingKit dependency.

## Onboarding System (added 2026-02-27)

- **Files**: `OnboardingView.swift`, `HomeKitSetupView.swift`, `IntegrationSetupView.swift` in `Sources/homeclaw/Views/`
- **Scene delegate**: `OnboardingSceneDelegate` in `HomeClawApp.swift` (follows same pattern as `SettingsSceneDelegate`)
- **State tracking**: `UserDefaults.standard.bool(forKey: "isOnboardingCompleted")` — matches OnboardingKit convention
- **Auto-open**: In `didFinishLaunchingWithOptions`, checks the key and opens onboarding scene with 0.5s delay if incomplete
- **Multi-step flow**: Welcome → HomeKit Status → Home Selection (if 2+ homes) → Integration Setup → All Set
- **Main view struct**: `OnboardingFlowView` (not `OnboardingView` to avoid conflicts with OnboardingKit internal type)

## SwiftUI-Onboarding (OnboardingKit) Dependency

- **v1.0.0 API is limited**: Module name is `OnboardingKit`, product is `OnboardingKit`
- The `main` branch has a newer API (`WelcomeScreen.apple()`, `Onboarding` module) but v1.0.0 doesn't
- `FeatureInfo` has public init but INTERNAL stored properties — can't read them back
- Currently using the library for future compatibility; custom welcome screen built instead
- To reset onboarding for testing: `defaults delete com.shahine.homeclaw isOnboardingCompleted`

## Key Patterns

- **Scene gating**: `static var onboardingRequested` flag prevents UIKit scene session restoration from showing the window
- **Catalyst ObjC runtime**: `activateIgnoringOtherApps:`, `center`, `orderFrontRegardless` for window management in accessory mode
- **HomeKit observation**: `.homeKitStatusDidChange` notification carries `ready` and `homeNames` in userInfo
- **Integration install methods**: `IntegrationSetupView` replicates the install logic from `IntegrationsSettingsView` (posix_spawn, AppleScript for admin)
