// SPDX-License-Identifier: GPL-3.0-only
// Native system-framework-only provider; no host module or web content.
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

// Alias selects the property-wrapper type, not the newer SDK's same-named macro.
private typealias StoredState<Value> = SwiftUI.State<Value>
private let accent = Color(red: 0.62, green: 0.71, blue: 0.94)

@MainActor
private struct VikunjaTab: View {
    @ObservedObject var model: VikunjaModel
    let context: TabContext
    var compact: Bool { context.presentation == .compact }
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 7) {
                    HStack(alignment: .center, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("Vikunja").fontWeight(.semibold).fixedSize()
                            projectSelector
                            // Only the age label ticks; the rest redraws on model changes.
                            TimelineView(.periodic(from: .now, by: 15)) { time in
                                Text(model.freshness(now: time.date))
                                    .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }.layoutPriority(1)
                        Spacer(minLength: 0)
                        bucketSelectors
                    }
                    if let error = model.error {
                        Text(error + (model.snapshot == nil ? "" : " Showing previous data."))
                            .font(.system(size: compact ? 8 : 9, design: compact ? .monospaced : .default))
                            .foregroundStyle(.orange).lineLimit(2).help(error)
                    }
                    if !model.configured {
                        Text(model.settingsError ?? "Set the server URL and API token in extension settings.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if let snapshot = model.snapshot {
                        let tasks = snapshot.buckets.first(where: { $0.id == model.selection })?.tasks ?? []
                        if tasks.isEmpty {
                            Text(snapshot.buckets.isEmpty ? "This Kanban view has no buckets. Set up buckets in Vikunja." : "This bucket is empty.")
                                .foregroundStyle(.secondary).padding(.vertical, 10)
                        } else {
                            ScrollView(.horizontal) {
                                LazyHStack(alignment: .top, spacing: compact ? 7 : 10) {
                                    ForEach(tasks) { task in
                                        // Each card owns vertical overflow; the rail keeps the
                                        // host's remaining height and its scrollbar at the bottom.
                                        ScrollView(.vertical) {
                                            card(task, projects: snapshot.projects)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }.frame(width: cardWidth)
                                    }
                                }.frame(maxHeight: .infinity, alignment: .topLeading)
                                    .padding(.bottom, 2)
                            }.id(model.selection).scrollIndicators(.visible)
                                .frame(maxHeight: .infinity, alignment: .topLeading)
                        }
                    } else if model.loading {
                        HStack { ProgressView().controlSize(.small); Text("Loading projects and Kanban view…") }
                            .padding(.vertical, 8)
                    } else if let message = model.setupMessage {
                        Text(message).foregroundStyle(.secondary)
                    }
        }.padding(2)
        .font(.system(size: compact ? 9 : 10))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.black).preferredColorScheme(.dark).clipped().disabled(!model.available)
    }
    private var projectSelector: some View {
        Menu {
            Section("Projects") {
                ForEach(model.projects) { project in
                    projectButton(project)
                }
            }
            Section("Saved filters") {
                ForEach(model.savedFilters) { project in
                    projectButton(project)
                }
            }
            Divider()
            Button("Refresh projects and saved filters") { model.discover() }
        } label: {
            Text(model.projectTitle)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: compact ? 72 : 120, alignment: .leading)
        }
        .menuStyle(.borderlessButton).controlSize(.mini).fixedSize(horizontal: false, vertical: true)
        .tint(accent).disabled(!model.configured)
        .help("Project or saved filter: \(model.projectTitle)")
        .accessibilityLabel("Project or saved filter")
    }
    private func projectButton(_ project: VikunjaProject) -> some View {
        Button { model.selectProject(project.id) } label: {
            if model.projectID == project.id {
                Label(project.title, systemImage: "checkmark")
            } else {
                Text(project.title)
            }
        }
    }
    /// Same control as Homelab's Current/Services switch: mini segmented, 9 pt, 16 pt tall,
    /// 66 pt per segment minimum. Long titles widen it; past half the header it scrolls.
    @ViewBuilder private var bucketSelectors: some View {
        if let buckets = model.snapshot?.buckets, !buckets.isEmpty {
            ScrollView(.horizontal) {
                Picker("Bucket", selection: $model.selection) {
                    ForEach(buckets) { bucket in
                        Text(verbatim: "\(bucket.title)  \(bucket.count)").tag(Optional(bucket.id))
                    }
                }
                .pickerStyle(.segmented).controlSize(.mini).labelsHidden()
                .frame(minWidth: CGFloat(buckets.count) * 66)
                .fixedSize()
                .frame(minWidth: selectorWidth, alignment: .trailing)
            }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
                .frame(width: selectorWidth)
                .help("Server Kanban buckets for the selected project view. Progress does not determine membership.")
        }
    }
    private var selectorWidth: CGFloat {
        max(0, (context.contentSize.width - 4) / 2)
    }
    private var cardWidth: CGFloat {
        max(100, min(compact ? 150 : 174, context.contentSize.width - 16))
    }
    private func card(_ task: VikunjaTask, projects: [Int64: String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if task.done { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done") }
                Text("#\(task.id)").foregroundStyle(.secondary).lineLimit(1)
                if !compact {
                    Text(projects[task.project_id] ?? "Project #\(task.project_id)")
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(task.priorityTitle).foregroundStyle((task.priority ?? 0) >= 3 ? .orange : accent)
                    .lineLimit(1).help("Priority \(task.priority ?? 0): \(task.priorityTitle)")
            }.font(.system(size: compact ? 8 : 9, design: .monospaced))
            Text(task.title).font(.system(size: compact ? 10 : 12, weight: .medium))
                .foregroundStyle(task.done ? Color(white: 0.75) : .white)
                .lineLimit(compact ? 1 : 2).frame(maxWidth: .infinity, alignment: .leading)
                .help(task.title)
            if let labels = task.labels, !labels.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
                            let rgb = labelRGB(label.hex_color)
                            let color = rgb.map { Color(red: $0.0, green: $0.1, blue: $0.2) } ?? Color.gray
                            let light = rgb.map { 0.2126 * $0.0 + 0.7152 * $0.1 + 0.0722 * $0.2 > 0.55 } ?? false
                            Text(label.title).lineLimit(1).frame(maxWidth: 150)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .foregroundStyle(light ? .black : .white)
                                .background(color, in: RoundedRectangle(cornerRadius: 4))
                                .help(label.title)
                        }
                    }
                }.scrollIndicators(.hidden).font(.system(size: compact ? 8 : 9))
            }
            if let progress = task.progress {
                HStack(spacing: 5) {
                    GeometryReader { geometry in
                        Capsule().fill(Color(white: 0.18)).overlay(alignment: .leading) {
                            Capsule().fill(accent).frame(width: geometry.size.width * progress)
                        }
                    }.frame(height: 4)
                    Text("\(Int((progress * 100).rounded()))%").lineLimit(1).fixedSize()
                        .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
                }.accessibilityLabel("Explicit progress \(Int((progress * 100).rounded())) percent")
                    .help("API percent_done: \(progress)")
            }
            if compact {
                Text(projects[task.project_id] ?? "Project #\(task.project_id)")
                    .font(.system(size: 8)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(compact ? 7 : 9)
        .frame(width: cardWidth, alignment: .topLeading)
        .background(Color(red: 0.067, green: 0.067, blue: 0.075), in: RoundedRectangle(cornerRadius: compact ? 8 : 10))
        .overlay { RoundedRectangle(cornerRadius: compact ? 8 : 10).stroke(Color(white: 0.15), lineWidth: 1) }
    }
}

@MainActor
private struct VikunjaSettings: View {
    @ObservedObject var model: VikunjaModel
    @StoredState private var url: String
    @StoredState private var token = ""
    init(model: VikunjaModel) { self.model = model; _url = State(initialValue: model.baseURL) }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Server URL")
                    TextField("", text: $url, prompt: Text(verbatim: "https://vikunja.example")).labelsHidden()
                }
                GridRow {
                    Text("API token")
                    SecureField("", text: $token, prompt: Text(model.hasSavedToken == true ? "Saved in Keychain" : "Paste a read-only API token"))
                        .labelsHidden()
                }
            }.textFieldStyle(.roundedBorder).multilineTextAlignment(.leading)
            HStack(spacing: 8) {
                Button("Save", action: save).disabled(!edited).keyboardShortcut(.defaultAction)
                if let error = model.settingsError { Text(error).font(.caption).foregroundStyle(.red) }
            }
            Divider()
            Text("Choose a project or saved filter from the menu next to Vikunja in the notch.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.views.count > 1 {
                Picker("Kanban view", selection: Binding(get: { model.viewID }, set: { model.selectView($0) })) {
                    Text("Select a view").tag(nil as Int64?)
                    ForEach(model.views) { Text($0.title).tag(Optional($0.id)) }
                }
            }
            HStack(spacing: 8) {
                Button("Refresh projects and saved filters") { model.discover() }.disabled(model.loading)
                if model.loading { ProgressView().controlSize(.small) }
                if let error = model.error { Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2) }
            }.disabled(!model.configured)
            Text("Read-only. The token is kept in your Keychain; leave the field blank to keep it. Clear the URL and save to remove it.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(minWidth: 420, maxWidth: .infinity, alignment: .topLeading)
        .disabled(!model.available)
        .onDisappear { model.settingsClosed() }
    }
    private var edited: Bool { !token.isEmpty || url.trimmingCharacters(in: .whitespacesAndNewlines) != model.baseURL }
    private func save() {
        model.configure(url: url, newToken: token)
        guard model.settingsError == nil else { return }
        token = ""
        url = model.baseURL
        model.discover()
    }
}

@MainActor
final class VikunjaController: NSHostingController<AnyView> {
    let model: VikunjaModel
    private var visible = false
    init(model: VikunjaModel, context: TabContext) {
        self.model = model
        super.init(rootView: AnyView(VikunjaTab(model: model, context: context)))
        preferredContentSize = context.contentSize.size
        view.identifier = NSUserInterfaceItemIdentifier("vikunja-" + context.presentation.rawValue)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    override func viewDidAppear() { super.viewDidAppear(); if !visible { visible = true; model.mount() } }
    override func viewDidDisappear() { super.viewDidDisappear(); if visible { visible = false; model.unmount() } }
    deinit {
        let model = model
        let wasVisible = visible
        MainActor.assumeIsolated { if wasVisible { model.unmount() } }
    }
}

@MainActor
private final class VikunjaPlugin {
    let model = VikunjaModel()
    let context: UnsafeMutableRawPointer?
    var command: BNExtensionCommand?
    var optedOut = false
    var settings: NSViewController?
    let tabs = strdup(#"{"tabs":[{"id":"vikunja","title":"Vikunja","symbol":"checklist","presentations":["regular","compact"]}]}"#)!
    init(context: UnsafeMutableRawPointer?, command: @escaping BNExtensionCommand) { self.context = context; self.command = command }
    func stop() { command = nil; model.stop(); settings = nil; free(tabs) }
}
@_cdecl("bn_extension_create_v1") @MainActor
public func createVikunja(_ context: UnsafeMutableRawPointer?, _ command: @escaping BNExtensionCommand) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged.passRetained(VikunjaPlugin(context: context, command: command)).toOpaque()
}
@_cdecl("bn_extension_destroy_v1") @MainActor
public func destroyVikunja(_ pointer: UnsafeMutableRawPointer) {
    guard Thread.isMainThread else { return }
    Unmanaged<VikunjaPlugin>.fromOpaque(pointer).takeRetainedValue().stop()
}
@_cdecl("bn_extension_update_v1") @MainActor
public func updateVikunja(_ pointer: UnsafeMutableRawPointer, _ bytes: UnsafePointer<UInt8>, _ count: Int) {
    guard Thread.isMainThread else { return }
    let plugin = Unmanaged<VikunjaPlugin>.fromOpaque(pointer).takeUnretainedValue()
    guard !plugin.optedOut, let command = plugin.command else { return }
    plugin.optedOut = true
    "presentation.artwork".withCString { command(plugin.context, $0, 0) }
    "presentation.active".withCString { command(plugin.context, $0, 0) }
}
@_cdecl("bn_extension_event_v1") @MainActor
public func eventVikunja(_ pointer: UnsafeMutableRawPointer, _ event: UnsafePointer<CChar>) {
    guard Thread.isMainThread else { return }
    Unmanaged<VikunjaPlugin>.fromOpaque(pointer).takeUnretainedValue().model.event(String(cString: event))
}
@_cdecl("bn_extension_settings_v1") @MainActor
public func settingsVikunja(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    let plugin = Unmanaged<VikunjaPlugin>.fromOpaque(pointer).takeUnretainedValue()
    if plugin.settings == nil {
        let settings = NSHostingController(rootView: VikunjaSettings(model: plugin.model))
        settings.preferredContentSize = CGSize(width: 460, height: 230)
        plugin.settings = settings
    }
    return plugin.settings.map { Unmanaged.passUnretained($0).toOpaque() }
}
@_cdecl("bn_extension_tabs_v1") @MainActor
public func tabsVikunja(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return UnsafePointer(Unmanaged<VikunjaPlugin>.fromOpaque(pointer).takeUnretainedValue().tabs)
}
@_cdecl("bn_extension_tab_view_v2") @MainActor
public func tabVikunja(_ pointer: UnsafeMutableRawPointer, _ id: UnsafePointer<CChar>, _ json: UnsafePointer<CChar>) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, String(cString: id) == "vikunja", let context = TabContext.decode(json) else { return nil }
    let plugin = Unmanaged<VikunjaPlugin>.fromOpaque(pointer).takeUnretainedValue()
    guard plugin.model.available else { return nil }
    return Unmanaged.passRetained(VikunjaController(model: plugin.model, context: context)).toOpaque()
}
