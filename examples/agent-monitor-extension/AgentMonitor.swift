// SPDX-License-Identifier: GPL-3.0-only
// Standalone native UI; only system frameworks cross into this bundle.
import AppKit
import SwiftUI
import Combine

public typealias BNExtensionCommand = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Double) -> Void

struct TabContext: Decodable {
    enum Presentation: String, Decodable { case regular, compact }
    struct Size: Decodable {
        let width: CGFloat
        let height: CGFloat
        var valid: Bool { width.isFinite && height.isFinite && width > 0 && height > 0 }
        var size: CGSize { CGSize(width: width, height: height) }
    }
    let presentation: Presentation
    let displayID: String?
    let contentSize: Size
    static func decode(_ pointer: UnsafePointer<CChar>) -> Self? {
        let count = strnlen(pointer, 65_537)
        guard count <= 65_536,
              let value = try? JSONDecoder().decode(Self.self, from: Data(bytes: pointer, count: count)),
              value.contentSize.valid else { return nil }
        return value
    }
}

enum AgentPalette {
    static let needsInput = Color(red: 0.87, green: 0.64, blue: 0.32)
    static let working = Color(red: 0.73, green: 0.65, blue: 0.91)
    static let quiet = Color(white: 0.48)
}

@MainActor
private struct AgentsTab: View {
    @ObservedObject var model: AgentMonitorModel
    let presentation: TabContext.Presentation
    private let quiet = AgentPalette.quiet

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Agents").fontWeight(.semibold)
                Text(model.connection.label)
                    .font(.system(size: 8, design: .monospaced)).foregroundStyle(quiet)
                Spacer(minLength: 0)
                AgentNavigation(model: model)
                    .padding(.trailing, 6)
            }
            if model.page == .needsInput {
                if model.questions.isEmpty {
                    placeholder("No agent is waiting on you.")
                } else {
                    NeedsInputView(model: model, compact: presentation == .compact)
                }
            } else if model.sessions.isEmpty {
                placeholder("No agent sessions.")
            } else if presentation == .regular {
                GeometryReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                ForEach(model.sessions) { row in
                                    columns(width: proxy.size.width) {
                                        Text(row.host).foregroundStyle(quiet)
                                        Text(row.name).foregroundStyle(Color(white: 0.85)).help(row.name)
                                        Text(row.agent).foregroundStyle(quiet)
                                        state(row.state)
                                        AgeText(since: row.updatedAt).foregroundStyle(quiet)
                                    }
                                    .frame(height: 25).overlay(alignment: .bottom) { separator }
                                }
                            } header: {
                                columns(width: proxy.size.width) {
                                    Text("Host"); Text("Session"); Text("Agent"); Text("State"); Text("Updated")
                                }
                                .font(.system(size: 8, design: .monospaced)).foregroundStyle(quiet)
                                .frame(height: 16).background(.black)
                            }
                        }
                    }
                }
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(model.sessions) { row in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.name).foregroundStyle(Color(white: 0.85))
                                    .lineLimit(1).help(row.name)
                                HStack(spacing: 6) {
                                    Text(row.host).foregroundStyle(quiet)
                                    Text("· " + row.agent).foregroundStyle(quiet)
                                    Spacer(minLength: 2)
                                    state(row.state)
                                    AgeText(since: row.updatedAt).foregroundStyle(quiet).frame(width: 22, alignment: .trailing)
                                }.font(.system(size: 8, design: .monospaced))
                            }.padding(.vertical, 7).overlay(alignment: .bottom) { separator }
                        }
                    }
                }
            }
        }
        .font(.system(size: 9, design: .monospaced))
        .padding(2).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.black).preferredColorScheme(.dark).clipped().disabled(!model.isAlive)
    }

    private var separator: some View { Rectangle().fill(Color(white: 0.10)).frame(height: 1) }

    private func placeholder(_ text: String) -> some View {
        Text(text).foregroundStyle(quiet).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Percentages apply to the whole table width, including each cell's trailing inset.
    private func columns<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        ProportionalColumns().callAsFunction(content).frame(width: width).lineLimit(1)
    }

    private func state(_ value: HubSession.State) -> some View {
        let color: Color = value == .needsInput ? AgentPalette.needsInput : value == .working ? AgentPalette.working : Color(white: 0.45)
        let filled = value == .needsInput || value == .working
        return HStack(spacing: 4) {
            Circle().fill(filled ? color : .clear)
                .overlay { Circle().strokeBorder(color, lineWidth: filled ? 0 : 1) }
                .frame(width: 4, height: 4)
                .shadow(color: value == .working ? color.opacity(0.4) : .clear, radius: 3)
            Text(value.label).lineLimit(1)
        }.font(.system(size: 8, design: .monospaced)).foregroundStyle(color)
            .accessibilityElement(children: .ignore).accessibilityLabel(value.label)
    }
}

/// Relative age that re-renders itself every 10 seconds, without redrawing the table.
private struct AgeText: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { context in
            Text(Age.text(since: since, now: context.date))
        }
    }
}

private struct ProportionalColumns: Layout {
    private let fractions: [CGFloat] = [0.17, 0.39, 0.13, 0.17, 0.14]
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (index, view) in subviews.enumerated() {
            // A column without a fraction gets zero width instead of crashing.
            let width = index < fractions.count ? bounds.width * fractions[index] : 0
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: max(0, width - 6), height: bounds.height))
            x += width
        }
    }
}

@MainActor
final class AgentsController: NSHostingController<AnyView> {
    init(model: AgentMonitorModel, context: TabContext) {
        super.init(rootView: AnyView(AgentsTab(model: model, presentation: context.presentation)))
        preferredContentSize = context.contentSize.size
        view.identifier = NSUserInterfaceItemIdentifier("agents-" + context.presentation.rawValue)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
}

// MARK: Notch notification (live activity)

/// Shared notification geometry; the host removes it when it leaves the snapshot.
private struct AgentActivityRegion: View {
    let region: Int32
    let finished: Bool
    private var color: Color { finished ? Color(nsColor: AnswerStatusStyle.mint) : AgentPalette.needsInput }
    var body: some View {
        Group {
            if region == 0 {
                Circle().fill(color).frame(width: 7, height: 7)
            } else {
                Text(finished ? "Agent Finished" : "Input Needed").font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            }
        }
        .fixedSize()
        .accessibilityLabel(finished ? "Agent Finished" : "Agent input needed")
    }
}

@MainActor
private final class AgentActivityController: NSHostingController<AgentActivityRegion> {
    init(region: Int32, finished: Bool) {
        super.init(rootView: AgentActivityRegion(region: region, finished: finished))
        sizingOptions = [.preferredContentSize]
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
}

// MARK: Extension instance

@MainActor
final class AgentsPlugin {
    static let activityID = "input-needed"
    static let finishedActivityID = "agent-finished"
    let model: AgentMonitorModel
    let hub: LiveHub
    var settings: NSViewController?
    let context: UnsafeMutableRawPointer?
    var command: BNExtensionCommand?
    var optedOut = false
    let tabs = strdup(AgentTabIcon.publication())!
    private var activities: UnsafeMutablePointer<CChar>?
    private var publishedAttention: Bool
    private var publishedFinished: Bool
    private var attentionObservation: AnyCancellable?

    init(context: UnsafeMutableRawPointer?, model: AgentMonitorModel = AgentMonitorModel(), command: @escaping BNExtensionCommand) {
        self.model = model
        self.context = context
        self.command = command
        hub = LiveHub(model: model)
        // The host reads the first activities snapshot itself; only later flips notify it.
        publishedAttention = model.needsAttention
        publishedFinished = model.agentFinished
        attentionObservation = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.publishAttentionIfChanged() }
        }
    }

    private func publishAttentionIfChanged() {
        guard let command,
              model.needsAttention != publishedAttention || model.agentFinished != publishedFinished else { return }
        publishedAttention = model.needsAttention
        publishedFinished = model.agentFinished
        "activities.changed".withCString { command(context, $0, 0) }
    }

    func activitiesSnapshot() -> UnsafePointer<CChar> {
        var list: [[String: Any]] = []
        if model.needsAttention {
            list.append(["id": Self.activityID, "label": "Agent input needed", "relevance": "active"])
        }
        if model.agentFinished {
            list.append(["id": Self.finishedActivityID, "label": "Agent Finished", "relevance": "active"])
        }
        let json = String(data: try! JSONSerialization.data(withJSONObject: ["activities": list]), encoding: .utf8)!
        free(activities)
        activities = strdup(json)
        return UnsafePointer(activities!)
    }

    func stop() {
        command = nil
        attentionObservation = nil
        hub.stop()
        settings = nil
        model.stop()
        free(tabs)
        free(activities)
        activities = nil
    }
}

@_cdecl("bn_extension_create_v1") @MainActor
public func createAgents(_ context: UnsafeMutableRawPointer?, _ command: @escaping BNExtensionCommand) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged.passRetained(AgentsPlugin(context: context, command: command)).toOpaque()
}
@_cdecl("bn_extension_destroy_v1") @MainActor
public func destroyAgents(_ pointer: UnsafeMutableRawPointer) {
    guard Thread.isMainThread else { return }
    Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeRetainedValue().stop()
}
@_cdecl("bn_extension_update_v1") @MainActor
public func updateAgents(_ pointer: UnsafeMutableRawPointer, _ bytes: UnsafePointer<UInt8>, _ count: Int) {
    guard Thread.isMainThread else { return }
    let plugin = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue()
    guard !plugin.optedOut, let command = plugin.command else { return }
    plugin.optedOut = true
    "presentation.artwork".withCString { command(plugin.context, $0, 0) }
    "presentation.active".withCString { command(plugin.context, $0, 0) }
}
@_cdecl("bn_extension_event_v1") @MainActor
public func eventAgents(_ pointer: UnsafeMutableRawPointer, _ event: UnsafePointer<CChar>) {
    // Session state only ever comes from the hub, never from host lifecycle events.
}
@_cdecl("bn_extension_settings_v1") @MainActor
public func settingsAgents(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    let plugin = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue()
    if plugin.settings == nil {
        let controller = NSHostingController(rootView: HubSettings(hub: plugin.hub))
        // The host gives settings at least 200 pt; content sits at the top.
        controller.preferredContentSize = CGSize(width: 492, height: 200)
        plugin.settings = controller
    }
    return plugin.settings.map { Unmanaged.passUnretained($0).toOpaque() }
}
@_cdecl("bn_extension_tabs_v1") @MainActor
public func tabsAgents(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return UnsafePointer(Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue().tabs)
}
@_cdecl("bn_extension_tab_view_v2") @MainActor
public func tabAgents(_ pointer: UnsafeMutableRawPointer, _ id: UnsafePointer<CChar>, _ json: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, String(cString: id) == "agents", let context = TabContext.decode(json) else { return nil }
    let plugin = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue()
    guard plugin.model.isAlive else { return nil }
    return Unmanaged.passRetained(AgentsController(model: plugin.model, context: context)).toOpaque()
}
@_cdecl("bn_extension_activities_v1") @MainActor
public func activitiesAgents(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue().activitiesSnapshot()
}
@_cdecl("bn_extension_activity_view_v1") @MainActor
public func activityViewAgents(_ pointer: UnsafeMutableRawPointer, _ activityID: UnsafePointer<CChar>, _ region: Int32, _ displayID: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, region == 0 || region == 1 else { return nil }
    let plugin = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue()
    let id = String(cString: activityID)
    let finished = id == AgentsPlugin.finishedActivityID
    guard plugin.model.isAlive,
          (finished && plugin.model.agentFinished) || (id == AgentsPlugin.activityID && plugin.model.needsAttention) else { return nil }
    return Unmanaged.passRetained(AgentActivityController(region: region, finished: finished)).toOpaque()
}
