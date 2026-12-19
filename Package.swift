// swift-tools-version: 5.9
// Copyright (c) 2026 Harsh Vardhan Goswami (@theboringhumane).
// Attribution applies to the extension platform contributions.

import PackageDescription

// A focused, dependency-free test seam for the activity/widget hosts and package loader.
// Widget models and providers share the app module here as they do in Xcode;
// no duplicate model module or public Swift ABI is needed for this internal seam.
// The application itself continues to build with boringNotch.xcodeproj.
let package = Package(
    name: "BoringNotchActivityHost",
    platforms: [.macOS(.v14)],
    targets: [
        .testTarget(
            name: "LockScreenWidgetTests",
            dependencies: ["boringNotch"],
            path: "boringNotchTests/LockScreenWidgets",
            sources: ["LockScreenWidgetTests.swift", "LockScreenWidgetRegistryTests.swift",
                      "LockScreenWidgetPresentationTests.swift", "LockScreenWidgetEditorTests.swift",
                      "LockScreenWidgetSecurePresentationControllerTests.swift",
                      "NowPlayingLockScreenWidgetTests.swift", "LockScreenWidgetSnappingTests.swift",
                      "LockScreenWidgetAppearanceSDKTests.swift"]
        ),
        .target(
            name: "boringNotch",
            path: "boringNotch/components",
            exclude: ["AnimatedFace.swift", "BottomRoundedRectangle.swift", "Calendar", "HoverButton.swift",
                      "LottieView.swift", "Music", "Notch/BoringExtrasMenu.swift", "Notch/BoringHeader.swift",
                      "Notch/BoringNotchSkyLightWindow.swift", "Notch/CompactHomeView.swift",
                      "Notch/LiveActivityStack.swift", "Notch/NotchHomeView.swift",
                      "Notch/NotificationLiveActivity.swift", "Notch/PowerStatusNotice.swift",
                      "Onboarding", "OSD", "Shelf", "Tabs",
                      "Settings/Views", "Settings/ListItemPopover.swift", "Settings/MusicSlotConfigurationView.swift",
                      "Settings/SettingsView.swift", "Settings/SettingsWindowController.swift", "Settings/SoftwareUpdater.swift",
                      "VisualEffectView.swift", "Webcam",
                      "LiveActivities/BoringBattery.swift", "LiveActivities/MarqueeTextView.swift",
                      "LiveActivities/BuiltinLiveActivityViews.swift", "LiveActivities/BluetoothNoticeManager.swift",
                      "LiveActivities/Extensions/ExtensionManager.swift"],
            sources: ["LockScreenWidgets", "Notch/NotchShape.swift", "Settings/LockScreenWidgetSnapping.swift", "Settings/LockScreenWidgetPicker.swift", "LiveActivities/Core", "LiveActivities/LiveActivityCenter.swift",
                      "LiveActivities/NotchActivityHost.swift", "LiveActivities/NotchActivityLayoutMetrics.swift",
                      "LiveActivities/LockedLiveActivityView.swift", "LiveActivities/NotificationActivitySource.swift",
                      "LiveActivities/MusicActivitySource.swift", "LiveActivities/BatteryActivitySource.swift",
                      "LiveActivities/OSDActivitySource.swift", "LiveActivities/FaceActivitySource.swift",
                      "LiveActivities/BluetoothActivitySource.swift", "LiveActivities/BluetoothNoticeLabel.swift",
                      "LiveActivities/Extensions/ExtensionActivity.swift", "LiveActivities/Extensions/ExtensionActivityDescriptor.swift",
                      "LiveActivities/Extensions/ExtensionArchive.swift", "LiveActivities/Extensions/ExtensionInstallation.swift",
                      "LiveActivities/Extensions/ExtensionPackage.swift", "LiveActivities/Extensions/ExtensionRuntime.swift",
                      "LiveActivities/Extensions/ExtensionSneakPeekDescriptor.swift", "LiveActivities/Extensions/ExtensionSneakPeek.swift",
                      "LiveActivities/Extensions/ExtensionSettingsContainer.swift",
                      "LiveActivities/Extensions/ExtensionTabDescriptor.swift", "LiveActivities/Extensions/ExtensionTabRegistry.swift",
                      "LiveActivities/Extensions/ExtensionTab.swift", "LiveActivities/Extensions/ExtensionCatalog.swift",
                      "LiveActivities/Extensions/ExtensionStore.swift", "LiveActivities/Extensions/ExtensionStoreTransfer.swift"]
        ),
        .testTarget(
            name: "ActivityHostTests",
            dependencies: ["boringNotch"],
            path: "boringNotchTests",
            exclude: ["LockScreenWidgets", "BundleIDResolverTests.swift", "CalendarBoundaryTests.swift", "CameraLifecycleTests.swift",
                      "MeetingLinkDetectorTests.swift", "NotchUIEventTests.swift", "NotificationPanelDetectionTests.swift",
                      "NowPlayingAvailabilityTests.swift", "OTPDetectorTests.swift", "PearWebSocketRequestTests.swift",
                      "PreferenceCompatibilityTests.swift"],
            sources: ["LiveActivityServiceTests.swift", "ReconcilingActivitySourceTests.swift",
                      "NotificationActivitySourceTests.swift", "MusicActivitySourceTests.swift", "BatteryActivitySourceTests.swift",
                      "OSDActivitySourceTests.swift", "FaceActivitySourceTests.swift", "BluetoothNoticeTests.swift",
                      "LowerSneakPeekStoreTests.swift", "BuiltinLowerSneakPeekAdapterTests.swift",
                      "NotchHoverRegionTests.swift", "LowerMusicLabelTests.swift",
                      "NotchActivityLayoutTests.swift", "ExtensionArchiveTests.swift",
                      "ExtensionPackageTests.swift", "ExtensionActivityDescriptorTests.swift", "LiveActivityCenterTests.swift",
                      "ExtensionCatalogTests.swift", "ExtensionStoreTransferTests.swift", "LockedLiveActivityViewTests.swift",
                      "ExtensionTabDescriptorTests.swift", "ExtensionTabRegistryTests.swift", "ExtensionTabScaleTests.swift",
                      "ExtensionTabInteractionTests.swift", "ExtensionSneakPeekDescriptorTests.swift",
                      "NotchWorkspaceLayoutTests.swift", "TabSwitchingTests.swift", "ExtensionSneakPeekHostTests.swift",
                      "ExtensionSettingsContainerTests.swift"]
        )
    ]
)
