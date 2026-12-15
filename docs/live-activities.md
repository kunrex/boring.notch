# Collapsed notch activities

Boring Notch owns presentation. An activity supplies a leading view, a trailing view, and a lifecycle descriptor. It never inserts a camera spacer, sizes the window, or decides which other feature to replace.

## Layers and ownership

- `LiveActivityService` is a main-actor lifecycle registry and deterministic selector. It depends on Foundation/Combine, an injectable selection policy, and an injectable deadline scheduler. It knows no feature names or view types.
- `LiveActivityCenter` binds registered identities to type-erased `NotchLiveActivity` renderers. Erasure happens at this heterogeneous collection boundary; individual providers retain normal SwiftUI view types.
- `NotchActivityHost` measures both regions, gives them equal bounded space around the centered camera exclusion area, clips each independently, and animates width changes. Reduced Motion disables its inherited and local animations. Its measured width also sizes the parent's chin/hover area.
- `NotificationActivitySource`, `MusicActivitySource`, `BatteryActivitySource`, `OSDActivitySource`, `FaceActivitySource`, and `BluetoothActivitySource` adapt feature state into registrations. Each owns its observation and uses the typed `ReconcilingActivitySource` helper for registration ownership and full-activity equality diffing. `ExtensionManager` is a separate adapter; it is not part of the scheduler.

`AppDelegate` retains the built-in sources for the application session, injects their publishers, current-input closures and content dependencies, and starts them at launch. Termination stops the sources and Bluetooth notice manager before destroying music state and cleaning up windows. Recreating a window for a display or lock transition does not recreate the sources. Selection is keyed by display UUID and surface. A desktop context can suppress ordinary content in fullscreen while still allowing system interrupts.

Source invalidations defer and coalesce the current-state read because `@Published` can emit before storage changes. The helper immediately reconciles on start, updates only unequal activities, and unregisters owned tokens on stop while canceling pending work. Current-state reconciliation expresses composite eligibility without requiring perfectly paired post/dismiss calls. A later invalidation can recover from a missed event; without another trigger, reconciliation does not guarantee recovery. Discrete payload/presentation changes flow through registration updates; injected observable models keep streaming telemetry in the views without registration churn. Music observes the existing `musicLiveActivityEnabled` AppStorage key through key-specific UserDefaults KVO; other inputs use feature-specific publishers.

Idle-face eligibility observes playback and expansion state independently of music activity visibility. Background arbitration alone would incorrectly show the face while music is playing if the music activity were disabled.

Descriptors and contexts default to `.desktop`. An activity must explicitly choose `.lockScreen` to render in `LockedLiveActivityView`, which has no route to desktop providers, expanded UI, or gesture handlers. `NotchWindowManager` closes ordinary windows before showing a separate noninteractive secure window, using the same two-side geometry. Only a locked, awake, active session can show that window, and only while “Show notch on lock screen” is on. With no eligible lock-screen activity, including after publisher withdrawal, it shows a decorative lock icon. Lock and unlock animate the side allocation per display (desktop closes, then the secure host opens; the secure host retracts, then the desktop is recreated); see [the lock-screen surface contract](extensions.md). Display and preference changes reconcile secure windows without creating a second provider instance for unchanged geometry.

## Implementing an in-process provider

```swift
@MainActor
struct DownloadActivity: NotchLiveActivity {
    let progress: Double
    var descriptor: LiveActivityDescriptor {
        LiveActivityDescriptor(
            id: LiveActivityID(namespace: "com.example.downloads", name: "download-42"),
            priority: 25
        )
    }
    func leading(context: LiveActivityViewContext) -> some View {
        Image(systemName: "arrow.down.circle")
    }
    func trailing(context: LiveActivityViewContext) -> some View {
        Text(progress, format: .percent.precision(.fractionLength(0)))
    }
}

// A controller or service owns this token, not a transient View.body evaluation.
let registration = try center.register(DownloadActivity(progress: 0))
try registration.update(DownloadActivity(progress: 0.5))
registration.end()         // hide, retaining ownership of this ID
try registration.update(DownloadActivity(progress: 0.75)) // new activation
registration.unregister() // terminal; releases the ID and renderer
```

An observable provider may update its own view model without updating its descriptor. Repeated payload updates must keep the activity ID stable; changing an ID means a new activity. Sources explicitly unregister during teardown. Dropping a token also schedules cleanup on the main actor. Duplicate registrations fail instead of silently replacing another owner. Old tokens and canceled deadline callbacks cannot mutate a replacement registration.

An ID has separate namespace and name fields. A transport adapter assigns the namespace from the verified source, validates its wire data, and owns its registration tokens. Do not expose a raw `register(anyNamespace:)` command to external callers.

## Selection contract

The default policy orders by presentation class, priority, then activation order, with a deterministic identity tie-breaker. It has three presentation classes:

| Class | Meaning | User browsing |
| --- | --- | --- |
| interrupt | Temporary system ownership, such as inline OSD or power status | Cannot be swiped away |
| activity | Ongoing or transient activity, such as music, notifications, or downloads | Cycles by stable identity |
| background | Idle fallback | Considered when no ordinary activity is eligible |

The user can select an existing lower-priority activity. A **new activation** at the same or higher priority interrupts that choice. Refreshing the same active ID does not. When the interrupting activity ends, the earlier user choice resumes if it is still eligible. System interrupts leave that choice intact. Selection on one display does not change selection on another.

Lifetimes are persistent or absolute deadlines. A single cancelable deadline per registration replaces polling. Renewing a deadline invalidates the old callback; snapshots also filter expired content even if the event loop has not delivered the callback yet. The notification manager remains the owner of notification timing and hover holds; the adapter does not start a competing timer.

`LiveActivitySelectionPolicy` can replace ordering and selection without changing providers or layout. `LiveActivityScheduling` makes clock and expiry behavior testable. Keep app policy here rather than adding feature switches to ContentView.

## Geometry and interaction

The host reserves the current display's camera width plus edge clearance. Each side receives the larger of the two intrinsic widths, capped to half of the remaining window width. This intentionally balances asymmetric and one-sided content so the camera remains centered. The total remains within the existing 640-point window budget (including outer padding). Providers should truncate or adapt within their bounded region and never rely on drawing outside it.

Only side contents transition; the protected center never slides across the camera. Width measurement renders one copy of provider content, avoiding duplicate timers or AppKit controllers. Extensions return a fresh controller for each region/display. Horizontal browsing is owned by the activity stack; media track gestures apply only when music owns the slot and the stack is not browsable.

Hello/onboarding, the full-width Now Playing fallback notice, the expanded notch workspace, and legacy lower OSD/music peeks remain system presentations. They are not forced into a two-region collapsed activity. Expanded notifications remain special-cased in `ContentView`, including their height, header/tab suppression, and hover hold; generalized expanded activity presentation is outside this contract. An extension does not replace these surfaces through this activity API.

The [independent lower sneak-peek capability](extensions.md#independent-lower-sneak-peeks) adds a separate JSON/native-view contribution, not another activity region or an association with the selected activity. Its last-publication-wins lower slot has no queue or restoration; extension code owns publication timing and withdrawal. Upper activity selection and fallback remain unchanged. Stage4 now reconciles extension publications into the app-lifetime `LowerSneakPeekStore.shared` and applies host-supplied session/display/fullscreen eligibility. Stage5 migrates built-in lower music/OSD publications through a per-display `BuiltinLowerSneakPeekAdapter` into that same store. The coordinator retains the single timer authority and separate raw state for inline OSD and the open header. Rendering/sizing requires exact current built-in slot identity; an extension replacement suppresses stale built-in lower content and blocks hover without erasing raw state. Preference withdrawal does not replay on re-enabling. Opening hides lower content; genuine open-to-closed transitions consume that display's slot, while incidental closes do not clear extensions. Stage6 mounts clipped native extension views in a finite one-row lower boundary and advertises `sneakPeekVersion:1`. Width follows the closed upper region within the existing window budget; native preferred sizes cannot resize it. Exact accepted-publication/runtime/snapshot authorization occurs only before mounting, without registry reconciliation from view layout. Lower native bounds exclude parent tap/pan/scroll/drop handling while the upper notch remains interactive. No tab keyboard or popover keep-open scope is installed. See the geometry evidence in the extension contract; the [Stage7 Focus Timer demo](../examples/live-activity-extension/README.md#try-the-independent-lower-peek-no-25-minute-wait) now uses existing controls to publish an independent short summary, including “Focus finished” after removing its upper activity, then explicitly withdraws after an extension-owned eight-second timer. Its smoke checks support detection, native contexts, sequence stability during live updates, replacement/republication, deterministic withdrawal and retained-model teardown. Physical interaction/display validation remains pending; see the example's manual checklist.

## Independent extensions

The Swift protocol is an internal host contract, not a binary SDK. Independently compiled bundles use the versioned C/AppKit boundary in [extension-api.h](extension-api.h). The adapter turns their publications into the same registrations and supplies the same generic layout. See [extensions.md](extensions.md) and the standalone example for packaging, lifecycle, and ZIP installation.

## Validation

`swift test --jobs 4` builds a focused, dependency-free package from the actual host/installer sources and runs lifecycle, renderer ownership, geometry, wire-validation, archive, and publisher-trust tests. It includes the shared reconciler, all six built-in activity sources, and focused source/Bluetooth tests. It excludes production built-in views, `BluetoothNoticeManager`, `ExtensionManager`, and app/window orchestration, so package success alone does not validate production publisher wiring, SwiftUI integration or app lifecycle behavior. It does not start the application or request its system permissions. The Xcode project remains the application build.

`examples/live-activity-extension/smoke.sh` loads the independently compiled example through the real runtime and renders it through the real activity host on two simulated display contexts. It checks native size-only updates as well as SwiftUI payload updates. This is a native rendering harness, not evidence of physical multi-monitor or system-gesture behavior.

Before release, exercise real mouse/trackpad browsing, VoiceOver actions, open/close album-art transitions, music inline-peek and preference toggles, notification hover holds and dismissal, battery interrupts, OSD targeting and write-through on physical displays, idle-face exclusion, Bluetooth behavior, source teardown, fullscreen, and Reduced Motion in the running signed app. Production Developer ID/notarization acceptance also requires a signed distribution test; ad-hoc development fixtures do not establish it.
