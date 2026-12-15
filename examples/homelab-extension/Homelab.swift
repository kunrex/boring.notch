// SPDX-License-Identifier: GPL-3.0-only
// Standalone native extension: system frameworks only, no host module.
import AppKit
import SwiftUI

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
              let context = try? JSONDecoder().decode(Self.self, from: Data(bytes: pointer, count: count)),
              context.contentSize.valid else { return nil }
        return context
    }
}

private let mint = Color(red: 0.55, green: 0.89, blue: 0.82)
private let blue = Color(red: 0.61, green: 0.76, blue: 0.98)
private let lilac = Color(red: 0.74, green: 0.67, blue: 0.95)

private extension ServiceStatus {
    var color: Color {
        switch self {
        case .healthy: mint
        case .degraded: .yellow
        case .down: .red
        case .unknown, .scaledToZero: .gray
        }
    }
}

/// Everything derived from the model and clock, computed once per render.
private struct Snapshot {
    let currentLabel: String
    let servicesLabel: String
    let summary: ServiceSummary
}

@MainActor
private struct HomelabTab: View {
    @ObservedObject var model: HomelabModel
    let presentation: TabContext.Presentation

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            let snapshot = snapshot(at: timeline.date)
            if presentation == .regular && model.regularPage == .services && !model.baseURL.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    heading(snapshot)
                    services(snapshot.summary)
                }.padding(2)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 8) {
                        heading(snapshot)
                        if model.baseURL.isEmpty {
                            Text("Set an HTTPS API origin in extension settings.")
                                .foregroundStyle(.secondary).padding(.vertical, 12)
                        } else if presentation == .regular {
                            regular(snapshot)
                        } else {
                            compact(snapshot)
                        }
                    }
                    .padding(2)
                }
            }
        }
        .font(.system(size: 10, design: .monospaced))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.black)
        .preferredColorScheme(.dark)
        .clipped()
    }

    private func snapshot(at now: Date) -> Snapshot {
        let servicesFresh = model.servicesFresh(now: now)
        return Snapshot(
            currentLabel: freshness(model.current?.updatedAt, fresh: model.currentFresh(now: now), error: model.currentError, now: now),
            servicesLabel: freshness(model.services?.updatedAt, fresh: servicesFresh, error: model.servicesError, now: now),
            summary: ServiceSummary(model.services, fresh: servicesFresh))
    }

    private func heading(_ snapshot: Snapshot) -> some View {
        let showingServices = presentation == .regular && model.regularPage == .services
        return HStack(spacing: 8) {
            Text("Homelab").fontWeight(.semibold)
            Spacer(minLength: 4)
            Text(showingServices ? snapshot.servicesLabel : snapshot.currentLabel)
                .foregroundStyle(.secondary)
            if presentation == .regular {
                Picker("Homelab view", selection: $model.regularPage) {
                    ForEach(HomelabModel.RegularPage.allCases, id: \.self) { page in
                        Text(page.rawValue).tag(page)
                    }
                }
                .pickerStyle(.segmented).controlSize(.mini).labelsHidden()
                .frame(width: 132).disabled(!model.available)
            }
        }
    }

    private func services(_ summary: ServiceSummary) -> some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(Array(summary.rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 10) {
                            Text(row.name).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading).help(row.name)
                            replicas(row).frame(width: 88, alignment: .leading)
                            Text(memory(row.memoryWorkingSetBytes)).frame(width: 72, alignment: .trailing)
                            Text(row.status.rawValue).font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(row.status.color).frame(width: 76, alignment: .trailing)
                        }
                        .frame(height: 25)
                        .overlay(alignment: .bottom) { Rectangle().fill(Color(white: 0.09)).frame(height: 1) }
                    }
                    if summary.rows.isEmpty {
                        Text(summary.known ? "No deployments" : "Services unknown")
                            .foregroundStyle(.secondary).padding(.vertical, 12)
                    }
                } header: {
                    HStack(spacing: 10) {
                        Text("Namespace / deployment").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Ready").frame(width: 88, alignment: .leading)
                        Text("Memory").frame(width: 72, alignment: .trailing)
                        Text("Status").frame(width: 76, alignment: .trailing)
                    }
                    .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
                    .frame(height: 16).background(.black)
                }
            }
        }.help("Deployment readiness, not HTTP uptime. Memory is observed container working-set bytes, not guaranteed complete coverage.")
    }

    private func replicas(_ row: ServiceRow) -> some View {
        HStack(spacing: 4) {
            if let desired = row.desired, let available = row.available,
               desired.isFinite, available.isFinite, desired >= 0, available >= 0 {
                HStack(spacing: 2) {
                    ForEach(0..<Int(min(4, desired)), id: \.self) { slot in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Double(slot) < available ? mint : Color.yellow.opacity(0.35))
                            .frame(width: 4, height: 8)
                    }
                }.accessibilityHidden(true)
            }
            Text("\(number(row.available, decimals: 0))/\(number(row.desired, decimals: 0))")
                .foregroundStyle(.secondary)
        }
    }

    private func regular(_ snapshot: Snapshot) -> some View {
        GeometryReader { geometry in
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("HOST / CURRENT").foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        Text("\(number(model.current?.processCount, decimals: 0)) proc · load1 \(number(model.current?.load1, decimals: 2))")
                            .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text("CPU").foregroundStyle(.secondary).frame(width: 26, alignment: .leading)
                        meter("CPU", model.current?.metrics?.cpuPercent)
                        Text(number(model.current?.metrics?.cpuPercent, suffix: "%")).frame(width: 46, alignment: .trailing)
                    }
                    HStack(spacing: 8) {
                        Text("RAM").foregroundStyle(.secondary).frame(width: 26, alignment: .leading)
                        GeometryReader { proxy in
                            Capsule().fill(Color(white: 0.15)).overlay(alignment: .leading) {
                                Capsule().fill(blue).frame(width: proxy.size.width * fraction(model.current?.metrics?.memoryPercent))
                            }
                        }.frame(height: 4)
                        Text(number(model.current?.metrics?.memoryPercent, suffix: "%")).frame(width: 46, alignment: .trailing)
                    }
                    HStack(spacing: 10) {
                        Text("Disk \(number(model.current?.metrics?.diskPercent, suffix: "%"))")
                        network
                    }.font(.system(size: 9, design: .monospaced))
                }
                .frame(width: max(0, (geometry.size.width - 16) * 0.58))
                VStack(alignment: .leading, spacing: 5) {
                    serviceHeading(snapshot)
                    ForEach(Array(snapshot.summary.exceptions.prefix(2).enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 3) {
                            Text(row.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 2)
                            Text("\(number(row.available, decimals: 0))/\(number(row.desired, decimals: 0))")
                        }
                        .foregroundStyle(row.status.color)
                        .help("\(row.name): \(row.status.rawValue)")
                    }
                    Text(counts(snapshot.summary)).foregroundStyle(.secondary).font(.system(size: 8, design: .monospaced))
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(Color(white: 0.15)).frame(width: 1) }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.frame(height: 100)
    }

    private func compact(_ snapshot: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack { Text("CPU").foregroundStyle(.secondary); Spacer(minLength: 2); Text(number(model.current?.metrics?.cpuPercent, suffix: "%")) }
                    meter("CPU", model.current?.metrics?.cpuPercent)
                    Text("RAM \(number(model.current?.metrics?.memoryPercent, suffix: "%")) · Disk \(number(model.current?.metrics?.diskPercent, suffix: "%"))")
                        .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(8).background(Color(white: 0.055), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 8) {
                    Text("Network · 5m rates").foregroundStyle(.secondary)
                    Text(rate(totalNetwork)).font(.system(size: 16, weight: .semibold, design: .monospaced))
                    network.font(.system(size: 8, design: .monospaced))
                }.frame(maxWidth: .infinity).padding(8).background(Color(white: 0.055), in: RoundedRectangle(cornerRadius: 9))
            }
            HStack(alignment: .top) {
                serviceHeading(snapshot)
                Spacer(minLength: 4)
                Text(counts(snapshot.summary))
                    .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
    }

    private var totalNetwork: Double? {
        guard let rx = model.current?.metrics?.networkReceiveBytesPerSecond,
              let tx = model.current?.metrics?.networkTransmitBytesPerSecond else { return nil }
        return rx + tx
    }
    private var network: some View {
        HStack(spacing: 8) {
            Text("↓ \(rate(model.current?.metrics?.networkReceiveBytesPerSecond))").foregroundStyle(blue)
            Text("↑ \(rate(model.current?.metrics?.networkTransmitBytesPerSecond))").foregroundStyle(lilac)
        }
    }
    /// Twelve-segment percentage meter; `title` names the metric for VoiceOver.
    private func meter(_ title: String, _ percent: Double?) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<12) { segment in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Double(segment) < fraction(percent) * 12 ? mint : Color(red: 0.12, green: 0.23, blue: 0.21))
            }
        }.frame(height: 9).accessibilityLabel("\(title) \(number(percent, suffix: "%"))")
    }
    private func fraction(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return 0 }
        return min(1, max(0, value / 100))
    }
    private func serviceHeading(_ snapshot: Snapshot) -> some View {
        let summary = snapshot.summary
        return VStack(alignment: .leading, spacing: 3) {
            Text(summary.known ? "\(summary.count(.healthy))/\(summary.rows.count) healthy" : "Services unknown")
                .foregroundStyle(summary.known && summary.exceptions.isEmpty ? mint : Color.secondary)
            Text(snapshot.servicesLabel)
                .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
        }.help("Deployment readiness, not HTTP uptime. Empty inventory is known only when deployment data is fresh.")
    }
    private func counts(_ summary: ServiceSummary) -> String {
        "\(summary.count(.degraded)) degraded · \(summary.count(.down)) down\n\(summary.count(.unknown)) unknown · \(summary.count(.scaledToZero)) scaled-zero"
    }
    private func freshness(_ date: String?, fresh: Bool, error: String?, now: Date) -> String {
        let state = error ?? (fresh ? "Evaluated" : "Stale / missing")
        guard let evaluated = evaluationDate(date) else { return state }
        return "\(state) \(max(0, Int(now.timeIntervalSince(evaluated))))s ago"
    }
}

@MainActor
private struct HomelabSettings: View {
    @ObservedObject var model: HomelabModel
    @State private var draft: String
    @State private var invalid = false
    static let height: CGFloat = 200
    init(model: HomelabModel) { self.model = model; _draft = State(initialValue: model.baseURL) }
    // The host already wraps this in a Form section titled with the extension name.
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("API origin")
                TextField("", text: $draft, prompt: Text(verbatim: "https://stats.example"))
                    .labelsHidden().textFieldStyle(.roundedBorder).onSubmit(save)
            }
            HStack(spacing: 8) {
                Button("Save", action: save).disabled(draft == model.baseURL)
                if invalid { Text("Use https://host or https://host:port").font(.caption).foregroundStyle(.red) }
            }
        }
        .onChange(of: draft) { invalid = false }
        // The host floors settings at 200pt and centres shorter content; fill that height and pin to the top.
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: .infinity, alignment: .topLeading)
        .disabled(!model.available)
    }
    private func save() { invalid = !model.configure(draft) }
}

@MainActor
final class HomelabController: NSHostingController<AnyView> {
    let model: HomelabModel
    private var visible = false
    init(model: HomelabModel, context: TabContext) {
        self.model = model
        super.init(rootView: AnyView(HomelabTab(model: model, presentation: context.presentation)))
        preferredContentSize = context.contentSize.size
        view.identifier = NSUserInterfaceItemIdentifier("homelab-" + context.presentation.rawValue)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    override func viewDidAppear() { super.viewDidAppear(); if !visible { visible = true; model.mount() } }
    override func viewDidDisappear() { super.viewDidDisappear(); if visible { visible = false; model.unmount() } }
    deinit {
        // All native controller ownership is main-thread-only under this ABI.
        let model = model
        let wasVisible = visible
        MainActor.assumeIsolated { if wasVisible { model.unmount() } }
    }
}

@MainActor
private final class HomelabPlugin {
    let model = HomelabModel()
    let context: UnsafeMutableRawPointer?
    var command: BNExtensionCommand?
    var optedOut = false
    var settings: NSViewController?
    let tabs = strdup(#"{"tabs":[{"id":"homelab","title":"Homelab","symbol":"server.rack","presentations":["regular","compact"]}]}"#)!
    init(context: UnsafeMutableRawPointer?, command: @escaping BNExtensionCommand) { self.context = context; self.command = command }
    func stop() { command = nil; model.stop(); settings = nil; free(tabs) }
}

@_cdecl("bn_extension_create_v1") @MainActor
public func createHomelab(_ context: UnsafeMutableRawPointer?, _ command: @escaping BNExtensionCommand) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged.passRetained(HomelabPlugin(context: context, command: command)).toOpaque()
}
@_cdecl("bn_extension_destroy_v1") @MainActor
public func destroyHomelab(_ pointer: UnsafeMutableRawPointer) {
    guard Thread.isMainThread else { return }
    Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeRetainedValue().stop()
}
@_cdecl("bn_extension_update_v1") @MainActor
public func updateHomelab(_ pointer: UnsafeMutableRawPointer, _ bytes: UnsafePointer<UInt8>, _ count: Int) {
    guard Thread.isMainThread else { return }
    let plugin = Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue()
    guard !plugin.optedOut, let command = plugin.command else { return }
    plugin.optedOut = true
    "presentation.artwork".withCString { command(plugin.context, $0, 0) }
    "presentation.active".withCString { command(plugin.context, $0, 0) }
}
@_cdecl("bn_extension_event_v1") @MainActor
public func eventHomelab(_ pointer: UnsafeMutableRawPointer, _ event: UnsafePointer<CChar>) {
    guard Thread.isMainThread else { return }
    Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue().model.event(String(cString: event))
}
@_cdecl("bn_extension_settings_v1") @MainActor
public func settingsHomelab(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    let plugin = Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue()
    if plugin.settings == nil {
        let settings = NSHostingController(rootView: HomelabSettings(model: plugin.model))
        settings.preferredContentSize = CGSize(width: 440, height: HomelabSettings.height)
        plugin.settings = settings
    }
    return plugin.settings.map { Unmanaged.passUnretained($0).toOpaque() }
}
@_cdecl("bn_extension_tabs_v1") @MainActor
public func tabsHomelab(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return UnsafePointer(Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue().tabs)
}
@_cdecl("bn_extension_tab_view_v2") @MainActor
public func tabHomelab(_ pointer: UnsafeMutableRawPointer, _ id: UnsafePointer<CChar>, _ json: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, String(cString: id) == "homelab", let context = TabContext.decode(json) else { return nil }
    let plugin = Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue()
    guard plugin.model.available else { return nil }
    return Unmanaged.passRetained(HomelabController(model: plugin.model, context: context)).toOpaque()
}
