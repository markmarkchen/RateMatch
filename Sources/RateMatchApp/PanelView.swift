import RateMatchCore
import RateMatchSystem
import SwiftUI

/// The menu-bar panel.
struct PanelView: View {
    @ObservedObject var model: AppModel
    /// What a click on the song copied, shown for a moment (or "Looking up…" while it finds the link).
    @State private var copied: String?
    @State private var copies = 0
    private static let lookingUp = "Looking up…"

    /// `copied`: the badge a click on the song shows, for the README picture.
    init(model: AppModel, copied: String? = nil) {
        self.model = model
        _copied = State(initialValue: copied)
    }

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
            HStack(alignment: .top, spacing: 6) {
                song
                reloadButton
            }
            .padding(.bottom, 6)
            formats
        }
    }

    /// The artwork and names; a click copies them.
    private var song: some View {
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
        .help(model.trackName.isEmpty ? "" : "Click to copy the song's Apple Music link")
        .overlay(alignment: .topTrailing) {
            if let copied {
                Label(copied, systemImage: copied == Self.lookingUp ? "magnifyingglass" : "checkmark")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                    .transition(.opacity)
            }
        }
    }

    /// Reads again what Music plays and the track's format, as when RateMatch started in the middle of a song.
    private var reloadButton: some View {
        Button { model.reload() } label: {
            ZStack {
                if model.reloading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .medium))
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .disabled(model.reloading)
        .help("Reload: read again what Music plays and the track's format")
        .accessibilityLabel(model.reloading ? "Reloading" : "Reload")
    }

    /// The track's format and the output's side by side, in large type; the next track under the track's. The
    /// output's numbers are coloured by their value (`Palette.scale`): it is what RateMatch sets.
    private var formats: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Track").font(.caption).foregroundStyle(.secondary)
                bigFormat(model.trackFormat, colored: false)
                if model.trackFormat != nil, let via = model.trackResolution {
                    Text(label(for: via).prefix(1).uppercased() + label(for: via).dropFirst())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("Next").foregroundStyle(.secondary)
                    Text(model.nextFormat.map { "\($0)" } ?? "not loaded yet")
                }
                .font(.callout)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Text("Output").font(.caption).foregroundStyle(.secondary)
                bigFormat(model.outputFormat, colored: true)
                Text(model.output?.name ?? "No output")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// "96 kHz  24 bit" in large, wide figures, side by side (the depth goes under the rate when the column is
    /// too narrow, as for 352.8 kHz); "–" when the format is not known.
    private func bigFormat(_ format: AudioFormat?, colored: Bool) -> some View {
        let figures = Font.system(size: 24, weight: .semibold).width(.expanded).monospacedDigit()
        let unit = Font.system(size: 11)
        return Group {
            if let format, format.sampleRate > 0 {
                let rate = Text(formatKHz(format.sampleRate)).font(figures)
                    .foregroundStyle(colored ? Palette.rate(format.sampleRate) : Color.primary)
                    + Text(" kHz").font(unit).foregroundStyle(.secondary)
                let depth = format.bitDepth.map { bits in
                    Text("\(bits)").font(figures).foregroundStyle(colored ? Palette.bits(bits) : Color.primary)
                        + Text(" bit").font(unit).foregroundStyle(.secondary)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) { rate; depth }
                    VStack(alignment: .leading, spacing: 0) { rate; depth }
                }
            } else {
                Text("–").font(figures).foregroundStyle(.tertiary)
            }
        }
        .lineLimit(1)
    }

    /// Copies "Title — Artist — Album" to the clipboard.
    /// The song's Apple Music link. When Music has not given it, it is looked up; if no song in the store
    /// matches, the title, artist and album are copied.
    private func copySongInfo() {
        guard !model.trackName.isEmpty, copied != Self.lookingUp else { return }
        let title = [model.trackName, model.trackArtist, model.trackAlbum].filter { !$0.isEmpty }.joined(separator: " — ")
        if model.trackLink == nil { show(Self.lookingUp, hideAfter: nil) }
        Task { @MainActor in
            let link = await model.songLink()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link ?? title, forType: .string)
            show(link == nil ? "No link found; copied the title" : "Link copied", hideAfter: link == nil ? 2.5 : 1.2)
        }
    }

    private func show(_ message: String, hideAfter seconds: Double?) {
        copies += 1
        let shown = copies
        withAnimation(.easeOut(duration: 0.15)) { copied = message }
        guard let seconds else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            guard shown == copies else { return }
            withAnimation(.easeIn(duration: 0.3)) { copied = nil }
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
            EventLogView(events: model.events)
                .frame(height: 150)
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
    var color: Color { Color(nsColor: nsColor) }

    var nsColor: NSColor {
        switch self {
        case .switched: return Palette.signalNS
        case .next: return Palette.boundaryNS
        case .problem: return .systemOrange
        default: return .secondaryLabelColor
        }
    }
}

/// The colours of RateMatch's icon: cyan for the output as it is now, amber for what comes next. Each has a light
/// and a dark value with enough contrast on the panel's background (4.9:1 and 7.5:1 for the cyan as text).
enum Palette {
    static let signalNS = adaptiveNS(light: 0x006D99, dark: 0x46C8FF)
    static let boundaryNS = adaptiveNS(light: 0xB86E00, dark: 0xFFC54D)
    static let signal = Color(nsColor: signalNS)
    static let boundary = Color(nsColor: boundaryNS)

    /// The output format's colours, the icon's sweep from cool to warm: the higher the rate (or the more bits),
    /// the warmer. Cyan, green, amber, coral; as text at least 4.6:1 in light mode and 5.6:1 in dark mode.
    static let scale: [Color] = [
        adaptive(light: 0x006D99, dark: 0x46C8FF),
        adaptive(light: 0x18733E, dark: 0x5BD98B),
        adaptive(light: 0x9A5B00, dark: 0xFFC54D),
        adaptive(light: 0xB33A0B, dark: 0xFF7A59),
    ]

    /// 44.1 and 48 kHz cyan, 88.2 and 96 kHz green, 176.4 and 192 kHz amber, 352.8 kHz and up coral.
    static func rate(_ hz: Double) -> Color { scale[hz < 60_000 ? 0 : hz < 120_000 ? 1 : hz < 240_000 ? 2 : 3] }

    /// 16-bit cyan, 24-bit green, 32-bit amber.
    static func bits(_ bits: Int) -> Color { scale[bits <= 16 ? 0 : bits <= 24 ? 1 : 2] }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: adaptiveNS(light: light, dark: dark))
    }

    private static func adaptiveNS(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}
