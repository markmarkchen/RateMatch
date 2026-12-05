import RateMatchCore
import RateMatchSystem
import SwiftUI

/// The menu-bar panel.
struct PanelView: View {
    @ObservedObject var model: AppModel
    /// Shows "Copied" for a moment after a click on the song copied it.
    @State private var copied = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            nowPlaying
            Divider()
            switchModes
            Divider()
            controls
            Divider()
            eventList
            warnings
            menuBarChoice
            footer
        }
        .padding(14)
        .frame(width: 360)
    }

    // MARK: sections

    private var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 10) {
                artworkView
                // Long names (classical titles) wrap in full instead of being cut off.
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.trackName.isEmpty ? "Nothing playing" : model.trackName)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.trackArtist.isEmpty {
                        Text(model.trackArtist)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !model.trackAlbum.isEmpty {
                        Text(model.trackAlbum)
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture { copySongInfo() }
            .help(model.trackName.isEmpty ? "" : "Click to copy the title, artist and album")
            .overlay(alignment: .topTrailing) {
                if copied {
                    Label("Copied", systemImage: "checkmark")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                        .transition(.opacity)
                }
            }
            .padding(.bottom, 4)
            row("Track", model.trackFormat.map { fmt in
                "\(fmt)" + (model.trackResolution.map { " · \(label(for: $0))" } ?? "")
            } ?? "unknown")
            row("Next", model.nextFormat.map { "\($0)" } ?? "not loaded yet")
            // The output's format stands out: it is what RateMatch sets.
            row("Output", model.output.map { d in
                Text("\(d.name) · ")
                    + (model.outputFormat.map {
                        Text("\($0)").fontWeight(.semibold).foregroundStyle(Palette.signal)
                    } ?? Text("?"))
            } ?? Text("none"))
        }
    }

    /// Copies "Title — Artist — Album" to the clipboard.
    private func copySongInfo() {
        guard !model.trackName.isEmpty else { return }
        let text = [model.trackName, model.trackArtist, model.trackAlbum].filter { !$0.isEmpty }
            .joined(separator: " — ")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation(.easeOut(duration: 0.15)) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.easeIn(duration: 0.3)) { copied = false }
        }
    }

    private var artworkView: some View {
        Group {
            if let image = model.artwork {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
                    .overlay(Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary))
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
    }

    /// What happens when the rate changes: Restart, Resume or Immediate, with the chosen one explained, and how
    /// long to wait after a switch before Music plays.
    private var switchModes: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("When the rate changes").font(.subheadline.weight(.medium))
                HStack(spacing: 6) {
                    ForEach(SwitchMode.allCases) { mode in modeButton(mode) }
                }
                Text(model.mode.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!model.enabled)

            if let device = model.output, device.isSwitchable {
                let delay = Binding(get: { model.settleDelay(for: device.uid) },
                                    set: { model.setSettleDelay($0, for: device.uid) })
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Settle time for \(device.name)")
                        Spacer()
                        Text(String(format: "%.2f s", delay.wrappedValue)).monospacedDigit()
                    }
                    Slider(value: delay, in: 0...2)
                    Text("Wait after the switch before Music plays, so the DAC has unmuted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .disabled(!model.enabled || model.mode == .immediate)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Play through")
                    Picker("Play through", selection: Binding(get: { model.output?.uid ?? "" },
                                                              set: { model.setSystemOutput(uid: $0) })) {
                        if model.output == nil { Text("None").tag("") }
                        ForEach(model.allOutputs) { d in Text(d.name).tag(d.uid) }
                    }
                    .labelsHidden()
                }
                GridRow {
                    Text("Sample rate")
                    HStack(spacing: 8) {
                        Toggle("Match the track", isOn: $model.enabled)
                            .toggleStyle(.checkbox)
                            .fixedSize()
                        if let device = model.output, device.availableRates.count > 1 {
                            Picker("Sample rate", selection: Binding(get: { model.outputRateChoice ?? 0 },
                                                                     set: { model.chooseRate($0) })) {
                                if model.outputRateChoice == nil { Text("–").tag(0.0) }
                                ForEach(device.availableRates, id: \.self) { rate in
                                    Text("\(formatKHz(rate)) kHz").tag(rate)
                                }
                            }
                            .labelsHidden()
                            .help("Choosing a rate sets it now and turns matching off.")
                        }
                    }
                }
                if let device = model.output, !model.outputDepths.isEmpty {
                    bitDepthRow(device)
                }
                GridRow {
                    Text("Switch rates on")
                    Picker("Switch rates on", selection: $model.onlyDeviceUID) {
                        Text("Any output that can switch").tag("")
                        ForEach(model.devices) { d in Text("Only \(d.name)").tag(d.uid) }
                        if !model.onlyDeviceUID.isEmpty, !model.devices.contains(where: { $0.uid == model.onlyDeviceUID }) {
                            let name = model.onlyDeviceName.isEmpty ? "the chosen device" : model.onlyDeviceName
                            Text("Only \(name) (not connected)").tag(model.onlyDeviceUID)
                        }
                    }
                    .labelsHidden()
                    .disabled(!model.enabled)
                }
            }
        }
    }

    /// Laid out like the sample-rate row: a "Match the track" checkbox, then a drop-down that shows the output's
    /// depth while matching, or the chosen depth otherwise. Tags: -1 = Highest, 0 = not known, otherwise bits.
    private func bitDepthRow(_ device: OutputDevice) -> some View {
        let setting = model.bitDepthSetting(for: device.uid)
        let shown: Int
        switch setting {
        case .matchTrack: shown = model.outputDepthChoice ?? 0
        case .highest: shown = -1
        case let .fixed(bits): shown = bits
        }
        return GridRow {
            Text("Bit depth")
            HStack(spacing: 8) {
                Toggle("Match the track", isOn: Binding(get: { model.matchesTrackBits },
                                                        set: { model.setMatchesTrackBits($0) }))
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("Use the fewest bits the output offers that hold the track's.")
                Picker("Bit depth", selection: Binding(get: { shown },
                                                       set: { model.chooseBitDepth($0 < 0 ? .highest : .fixed($0)) })) {
                    if shown == 0 { Text("–").tag(0) }
                    Text("Highest").tag(-1)
                    Divider()
                    ForEach(model.outputDepths) { depth in Text(depth.label).tag(depth.bits) }
                    if case let .fixed(bits) = setting, !model.outputDepths.contains(where: { $0.bits == bits }) {
                        Text("\(bits)-bit (not offered at this rate)").tag(bits)
                    }
                }
                .labelsHidden()
                .help("Choosing a depth sets it now and turns matching off.")
            }
        }
    }

    /// One of the three switch modes as a large button, its symbol over its name, styled like the menu-bar choices.
    private func modeButton(_ mode: SwitchMode) -> some View {
        let selected = model.mode == mode
        return Button { model.mode = mode } label: {
            VStack(spacing: 5) {
                Image(systemName: mode.symbol)
                    .font(.system(size: 22, weight: .medium))
                    .frame(height: 26)
                Text(mode.title).font(.callout.weight(selected ? .semibold : .regular))
            }
            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(mode.explanation)
        .accessibilityLabel(mode.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var eventList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Recent events").font(.subheadline.weight(.medium))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.events.suffix(20)) { e in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(Self.timeFormatter.string(from: e.date))
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                                Text(Image(systemName: e.kind.symbol))
                                    .foregroundStyle(e.kind.color)
                                    .frame(width: 14)
                                Text(e.text)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .id(e.id)
                        }
                    }
                }
                .frame(height: 150)
                .onAppear { if let last = model.events.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: model.events.count) { _, _ in
                    if let last = model.events.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder
    private var warnings: some View {
        let items = [
            model.losslessSwitcherRunning ? "LosslessSwitcher is running. Quit it: both apps would change the rate." : nil,
            model.permissionProblem,
            model.logProblem,
        ].compactMap { $0 }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(items, id: \.self) { text in
                    Label(text, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var menuBarChoice: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Menu bar").font(.subheadline.weight(.medium))
            HStack(spacing: 4) {
                ForEach(AppModel.symbolChoices, id: \.self) { symbol in
                    choice(selected: model.menuBarStyle == .icon && model.menuBarSymbol == symbol, help: symbol) {
                        Image(systemName: symbol)
                    } action: {
                        model.menuBarSymbol = symbol
                        model.menuBarStyle = .icon
                    }
                }
                choice(selected: model.menuBarStyle == .rate, help: "The output's sample rate") {
                    Text(model.menuBarRate ?? "96k").font(.callout.weight(.medium))
                } action: {
                    model.menuBarStyle = .rate
                }
            }
        }
    }

    private func choice<Content: View>(selected: Bool, help: String, @ViewBuilder content: () -> Content,
                                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content()
                .frame(minWidth: 26, minHeight: 24)
                .padding(.horizontal, 2)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.accentColor.opacity(0.22) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var footer: some View {
        HStack {
            Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin },
                                                  set: { model.setLaunchAtLogin($0) }))
                .toggleStyle(.checkbox)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
        }
    }

    // MARK: helpers

    private func row(_ title: String, _ value: String) -> some View { row(title, Text(value)) }

    private func row(_ title: String, _ value: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
            value.fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    private func label(for resolution: Resolution) -> String {
        switch resolution {
        case .fresh: return "from Music's log"
        case .preloaded: return "logged when Music preloaded it"
        case .named: return "from Music's log, by name"
        case .late: return "from Music's log (late)"
        case .script: return "from the library file"
        case .reread: return "read again at restart"
        case .seek: return "corrected after a seek"
        case .stream: return "from Music's stream player"
        }
    }
}

extension SwitchMode {
    /// Restart: back to the first note. Resume: pause, then carry on. Immediate: switch on the fly.
    var symbol: String {
        switch self {
        case .restart: return "backward.end.fill"
        case .resume: return "playpause.fill"
        case .immediate: return "bolt.fill"
        }
    }
}

extension EventKind {
    var symbol: String {
        switch self {
        case .track: return "music.note"
        case .format: return "waveform"
        case .next: return "text.line.first.and.arrowtriangle.forward"
        case .switched: return "arrow.left.arrow.right"
        case .playback: return "playpause"
        case .setting: return "slider.horizontal.3"
        case .app: return "info.circle"
        case .problem: return "exclamationmark.triangle.fill"
        }
    }

    /// Cyan for a switch done (where the output is now), amber for the next track (where it goes next), orange
    /// for a problem; the rest stay grey.
    var color: Color {
        switch self {
        case .switched: return Palette.signal
        case .next: return Palette.boundary
        case .problem: return .orange
        default: return .secondary
        }
    }
}

/// The colours of RateMatch's icon: cyan for the output as it is now, amber for what comes next. Each has a light
/// and a dark value with enough contrast on the panel's background (4.9:1 and 7.5:1 for the cyan as text).
enum Palette {
    static let signal = adaptive(light: 0x006D99, dark: 0x46C8FF)
    static let boundary = adaptive(light: 0xB86E00, dark: 0xFFC54D)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}
