// The panel that opens from the menu bar icon (and the screen-edge pinned
// panel): a header that is always on top (pin, Activity Monitor, appearance,
// settings, quit), then the CPU / GPU / Memory / Disk / Network / Top
// processes sections — or the settings, which never close the panel.

import SwiftUI

/// Section frames in the panel's (top-left based) window coordinates, used
/// by the window controller for hover tracking and detail placement.
struct SectionFramesKey: PreferenceKey {
    static var defaultValue: [SystemStatKind: CGRect] = [:]
    static func reduce(value: inout [SystemStatKind: CGRect], nextValue: () -> [SystemStatKind: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Callbacks from one hosted panel to its window controller.
final class PanelContext {
    var onSectionFrames: ([SystemStatKind: CGRect]) -> Void = { _ in }
    var onTapSection: (SystemStatKind) -> Void = { _ in }
    /// The screen-edge panel shows the per-section pin and Mute mode buttons.
    var showsMute = false
    /// The page this panel always shows (one pinned column per page); nil =
    /// the selected page, with page tabs.
    var page: Int?
}

struct MainPanelView: View {
    let model: AppModel
    let context: PanelContext
    @State private var contentHeight: CGFloat = 400

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(model: model, showsMute: context.showsMute, page: context.page)
                .controlsLayer()
            if Settings.pageCount > 1, !model.showSettings {
                PageTabs(model: model, fixedPage: context.page)
                    .controlsLayer()
            }
            Divider().padding(.horizontal, 10)
            ScrollView(.vertical, showsIndicators: contentHeight > model.maxPanelHeight) {
                Group {
                    if model.showSettings {
                        SettingsView(model: model)
                            .unfaded()
                    } else {
                        sections
                    }
                }
                .background(GeometryReader { geo in
                    Color.clear.preference(key: ContentHeightKey.self, value: geo.size.height)
                })
            }
            .frame(height: min(contentHeight, model.maxPanelHeight))
            .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
        }
        .frame(width: panelWidth)
        // "Pin full": the edge window spans the screen height; keep the
        // content at the top.
        .frame(maxHeight: context.showsMute && Settings.edgeFull ? .infinity : nil, alignment: .top)
        .panelOpacity()
        .onPreferenceChange(SectionFramesKey.self) { context.onSectionFrames($0) }
    }

    private var sections: some View {
        VStack(spacing: 0) {
            let order = Settings.sectionOrder
            let page = context.page ?? min(model.currentPage, Settings.pageCount - 1)
            let visible = order.filter { Settings.isOnPage($0, page) }
            ForEach(visible, id: \.self) { kind in
                let index = order.firstIndex(of: kind) ?? 0
                if kind != visible.first { SectionRule() }
                SectionHost(model: model, kind: kind, context: context,
                            index: index)
            }
        }
        .padding(.bottom, 6)
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// One section: reports its frame, shows a pin badge when its details are
/// pinned, and pins/unpins the details on click. Drag its title row up or
/// down to move it.
private struct SectionHost: View {
    let model: AppModel
    let kind: SystemStatKind
    let context: PanelContext
    let index: Int
    @State private var dropTargeted = false

    var body: some View {
        let s = model.snapshot
        let pinned = model.pinnedDetails.contains(kind)
        Group {
            switch kind {
            case .cpu: CPUStatsPanel(snapshot: s, refreshInterval: Settings.interval)
            case .gpu: GPUStatsPanel(snapshot: s, refreshInterval: Settings.interval)
            case .memory: MemoryStatsPanel(snapshot: s)
            case .disk: DiskStatsPanel(snapshot: s, refreshInterval: Settings.interval)
            case .network: NetworkStatsPanel(snapshot: s, refreshInterval: Settings.interval)
            case .processes: TopProcessesPanel(rows: Array(model.processes.topMemory.prefix(5)),
                                               total: s.memory.totalBytes)
            case .claude: ClaudeStatsPanel(model: model)
            case .clock: ClockStatsPanel(model: model)
            case .calendar: CalendarStatsPanel(model: model)
            case .battery: BatteryStatsPanel(snapshot: s)
            case .sensors: SensorsStatsPanel(snapshot: s)
            }
        }
        .overlay(alignment: .top) { dragHandle }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 6) {
                if context.showsMute {
                    // Edge-pinned panel: explicit button to keep the details open.
                    Button { context.onTapSection(kind) } label: {
                        Image(systemName: pinned ? "pin.fill" : "pin")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(pinned ? Color.accentColor : Color.secondary.opacity(0.5))
                            .textLayer()
                            .frame(width: 14, height: 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(pinned ? tr("Unpin details", "Desafixar detalhes")
                                 : tr("Keep these details open", "Manter estes detalhes abertos"))
                    let muted = Settings.isMuted(kind)
                    Button { model.toggleMute(kind) } label: {
                        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(muted ? Color.accentColor : Color.secondary.opacity(0.5))
                            .textLayer()
                            .frame(width: 14, height: 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(muted ? tr("Unmute: show details on hover", "Reativar: mostrar detalhes ao passar o mouse")
                                : tr("Mute: don't show details on hover", "Silenciar: não mostrar detalhes ao passar o mouse"))
                }
                // The edge panel has its own pin button, so << stays a hint.
                let pinBadge = pinned && !context.showsMute
                Image(systemName: pinBadge ? "pin.fill" : "chevron.left.2")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(pinBadge ? Color.accentColor : Color.secondary.opacity(0.5))
                    .textLayer()
                    .help(tr("Hover for details · click to keep them open",
                             "Passe o mouse para ver detalhes · clique para fixá-los"))
            }
            .padding(.top, 9)
            .padding(.trailing, 12)
        }
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(pinned ? Color.accentColor.opacity(0.08) : Color.clear)
            .padding(.horizontal, 4))
        .overlay {
            // A dragged section dropped here takes this section's place.
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(.horizontal, 4)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { context.onTapSection(kind) }
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let dragged = SystemStatKind(rawValue: raw),
                  dragged != kind else { return false }
            model.moveSection(dragged, to: index)
            return true
        } isTargeted: { dropTargeted = $0 }
        .background(GeometryReader { geo in
            Color.clear.preference(key: SectionFramesKey.self, value: [kind: geo.frame(in: .global)])
        })
    }

    /// The title row of the section: hold and drag it up or down.
    private var dragHandle: some View {
        Color.clear
            .frame(height: 30)
            .contentShape(Rectangle())
            .draggable(kind.rawValue) {
                Text(kind.detailTitle.uppercased())
                    .font(.system(size: StatsTheme.caption, weight: .bold))
                    .kerning(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            }
            .onHover { inside in
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            .help(tr("Drag to move this section up or down",
                     "Arraste para mover esta seção para cima ou para baixo"))
    }
}

/// Top 5 processes by memory (main panel section).
struct TopProcessesPanel: View {
    let rows: [ProcessRow]
    let total: UInt64

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("Top memory", "Top memória").uppercased())
                .font(.system(size: StatsTheme.caption, weight: .bold))
                .kerning(1)
                .foregroundStyle(Color(nsColor: .systemBlue))
                .textLayer()
                .frame(maxWidth: .infinity, alignment: .center)
            ProcessList(rows: rows, metric: .memory, total: total, compact: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(width: panelWidth)
    }
}

// MARK: - Header

private struct PanelHeader: View {
    let model: AppModel
    let showsMute: Bool
    var page: Int?

    var body: some View {
        // Title, < ■ >, then the buttons, tight enough for every control
        // to fit the 270 pt panel.
        HStack(spacing: 0) {
            Text("Sysbar").font(.system(size: 13, weight: .bold))
                .fixedSize()
                .layoutPriority(1)
            if showsMute && Settings.pinSide != nil {
                SideArrows(model: model, page: page).padding(.leading, 4)
            }
            Spacer(minLength: 6)
            HStack(spacing: showsMute ? 8 : 12) {
            PinButton(model: model, page: page, isEdge: showsMute)

            if showsMute {
                OpacityButton(model: model)
                let allMuted = Settings.allMuted
                Button(action: model.toggleMuteAll) {
                    Image(systemName: allMuted ? "speaker.slash.fill" : "speaker.slash")
                        .foregroundStyle(allMuted ? Color.accentColor : Color.primary)
                        .textLayer()
                }
                .help(allMuted ? tr("Unmute all: show details on hover", "Reativar tudo: mostrar detalhes ao passar o mouse")
                               : tr("Mute all: don't show details on hover", "Silenciar tudo: não mostrar detalhes ao passar o mouse"))
            }
            // The edge panel's header has the opacity and Mute all buttons
            // too; Activity Monitor stays in the menu bar panel only.
            if !showsMute {
                Button(action: model.openActivityMonitor) { Image(systemName: "waveform.path.ecg") }
                    .help(tr("Open Activity Monitor", "Abrir Monitor de Atividade"))
            }
            Button(action: model.cycleAppearance) { Image(systemName: Settings.appearance.symbol) }
                .help(tr("Appearance: ", "Aparência: ") + Settings.appearance.title)
            Button { model.showSettings.toggle() } label: {
                Image(systemName: model.showSettings ? "gearshape.fill" : "gearshape")
            }
            .help(tr("Settings", "Configurações"))
            Button(action: model.quit) { Image(systemName: "power") }
                .help(tr("Quit Sysbar", "Sair do Sysbar"))
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 13))
        .padding(.horizontal, showsMute ? 10 : 14)
        .padding(.vertical, 9)
    }
}

/// "< >" beside the title of a pinned panel: send this page to the left or
/// right edge of the screen.
private struct SideArrows: View {
    let model: AppModel
    var page: Int?

    var body: some View {
        let current = Settings.side(forPage: page)
        HStack(spacing: 0) {
            arrow("chevron.left", .left, current: current,
                  help: tr("Send to the left edge", "Enviar para a lateral esquerda"))
            // Float ↔ Full. Several pinned columns are always full height.
            let columns = Settings.pinnedPages.count > 1
            Button {
                Settings.pinFull.toggle()
                Settings.iconOpens = Settings.pinFull ? "full" : "float"
                model.pagesChanged()
            } label: {
                Image(systemName: Settings.edgeFull ? "square.fill" : "square")
                    .frame(width: 14, height: 16)
                    .contentShape(Rectangle())
            }
            .disabled(columns)
            .help(columns ? tr("With all pages pinned, every column is full height.",
                               "Com todas as páginas fixadas, cada coluna tem altura total.")
                          : Settings.pinFull ? tr("Full height: switch to Float", "Altura toda: mudar para Flutuante")
                                             : tr("Float: switch to Full height", "Flutuante: mudar para Altura toda"))
            arrow("chevron.right", .right, current: current,
                  help: tr("Send to the right edge", "Enviar para a lateral direita"))
        }
        .font(.system(size: 11, weight: .semibold))
    }

    private func arrow(_ symbol: String, _ side: PinSide, current: PinSide, help: String) -> some View {
        Button { model.sendPage(page, to: side) } label: {
            Image(systemName: symbol)
                .frame(width: 14, height: 16)
                .contentShape(Rectangle())
        }
        .disabled(current == side)
        .help(help)
    }
}

// MARK: - Settings

/// One metric in the "Menu bar icon" list, on one line: shown checkbox,
/// name, style menu, color menu and a ≡ handle to drag it elsewhere.
private struct MetricSettingsRow: View {
    let model: AppModel
    let metric: IconMetric
    let index: Int
    @State private var targeted = false

    var body: some View {
        let shown = Settings.metrics.contains(metric)
        HStack(spacing: 4) {
            Toggle(isOn: model.metricShown(metric)) {
                Text(metric.shortTitle).lineLimit(1)
            }
            .toggleStyle(.checkbox)
            .frame(width: 84, alignment: .leading)
            .help(metric.title)
            Picker("", selection: model.metricStyle(metric)) {
                ForEach(metric.styles) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 92)
            .disabled(!shown || metric.styles.count < 2)
            Menu {
                Picker("", selection: model.metricColor(metric)) {
                    ForEach(IconColorMode.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Image(systemName: Settings.colorMode(for: metric).symbol)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22)
            .disabled(!shown)
            .help(tr("Color: ", "Cor: ") + Settings.colorMode(for: metric).title)
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 16)
                .contentShape(Rectangle())
                .draggable(metric.rawValue) {
                    Text(metric.title)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                }
                .onHover { inside in
                    if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
                }
                .help(tr("Drag to reorder", "Arraste para reordenar"))
        }
        .font(.system(size: 12))
        .padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: 5)
            .fill(targeted ? Color.accentColor.opacity(0.15) : Color.clear)
            .padding(.horizontal, -4))
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let dragged = IconMetric(rawValue: raw),
                  dragged != metric else { return false }
            model.moveMetric(dragged, to: index)
            return true
        } isTargeted: { targeted = $0 }
    }
}

/// The Settings groups; one is open at a time.
enum SettingsSection: String, CaseIterable {
    case menuBar, dashboard, general, claude, grafana, updates

    var title: String {
        switch self {
        case .menuBar: return tr("Menu bar icon", "Ícone na barra de menus")
        case .dashboard: return tr("Dashboard items", "Itens do dashboard")
        case .general: return tr("General", "Geral")
        case .claude: return "Claude Code"
        case .grafana: return "Grafana / Prometheus"
        case .updates: return tr("Updates", "Atualizações")
        }
    }
}

/// A clickable group header with a disclosure arrow.
private struct SettingsGroupHeader: View {
    let section: SettingsSection
    let model: AppModel

    var body: some View {
        let open = model.settingsSection == section
        Button {
            model.settingsSection = open ? nil : section
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 12)
                Text(section.title).font(.system(size: 12, weight: .bold))
                Spacer()
            }
            .contentShape(Rectangle())
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
    }
}

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Clicking the menu bar icon opens", "Clicar no ícone da barra de menus abre"))
                .font(.system(size: 12, weight: .bold))
            Picker("", selection: model.iconOpens) {
                Text(tr("Float", "Flutuante")).tag("float")
                Text(tr("Full", "Altura toda")).tag("full")
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
            .help(tr("Float: at the screen edge, as tall as its content. Full: the whole height of the screen. Click outside to close; 📌 keeps it open.",
                     "Flutuante: na lateral da tela, com a altura do conteúdo. Altura toda: a altura inteira da tela. Clique fora para fechar; 📌 mantém aberto."))
            Divider()
            group(.menuBar) {
            Text(tr("Top to bottom = left to right. Drag ≡ to reorder.",
                    "De cima para baixo = da esquerda para a direita. Arraste ≡ para reordenar."))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            let order = Settings.order
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(order.enumerated()), id: \.element) { index, metric in
                    MetricSettingsRow(model: model, metric: metric, index: index)
                }
            }
            Toggle(tr("Show label (CPU, GPU, RAM…)", "Mostrar rótulo (CPU, GPU, RAM…)"), isOn: model.showLabel)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
            HStack(spacing: 6) {
                Text(tr("Spacing", "Espaçamento")).font(.system(size: 12))
                Slider(value: model.iconSpacing, in: 0...20).controlSize(.small).frame(width: 120)
                Text("\(Int(Settings.iconSpacing)) pt")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Text(tr("Text size", "Tamanho do texto")).font(.system(size: 12))
                Slider(value: Binding(get: { Settings.clockFontSize },
                                      set: { model.clockFontSize.wrappedValue = ($0 * 2).rounded() / 2 }),
                       in: 8...12)
                    .controlSize(.small).frame(width: 110)
                Text(String(format: "%.1f pt", Settings.clockFontSize))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            .help(tr("Size of every text in the menu bar: clock, Claude limits, temperature, used / free, network speed, percentages.",
                     "Tamanho de todos os textos na barra de menus: relógio, limites do Claude, temperatura, usado / livre, velocidade da rede, porcentagens."))
            }
            group(.dashboard) {
            PagesSettings(model: model)
            ClockZonesEditor(model: model)
            }
            group(.general) {
            LabeledContent(tr("Refresh", "Atualização")) {
                Picker("", selection: model.interval) {
                    ForEach(Settings.intervals, id: \.self) { v in
                        Text(v < 1 ? "\(Int(v * 1000)) ms" : "\(Int(v)) s").tag(v)
                    }
                }
                .labelsHidden()
                .frame(width: 90)
            }
            LabeledContent(tr("Charts show", "Gráficos mostram")) {
                Picker("", selection: model.chartWindow) {
                    ForEach(Settings.chartWindows, id: \.self) { w in
                        Text(tr("last ", "últimos ") + StatsFormat.duration(w)).tag(w)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
                .help(tr("Time span of every history chart (panel, details and menu bar). Sysbar always keeps the last 24 h in memory, so a longer span shows the data already recorded; longer spans average several samples per point.",
                         "Período de todos os gráficos de histórico (painel, detalhes e barra de menus). O Sysbar sempre guarda as últimas 24 h na memória, então um período maior já mostra os dados registrados; períodos longos fazem a média de várias amostras por ponto."))
            }
            LabeledContent(tr("Language", "Idioma")) {
                Picker("", selection: model.language) {
                    ForEach(Language.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 120)
            }
            LabeledContent(tr("Appearance", "Aparência")) {
                Picker("", selection: model.appearance) {
                    ForEach(AppAppearance.allCases) { Image(systemName: $0.symbol).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 120)
            }
            LabeledContent(tr("Pinned panel", "Painel fixado")) {
                Picker("", selection: model.pinFull) {
                    Text(tr("Float", "Flutuante")).tag(false)
                    Text(tr("Full height", "Altura toda")).tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 170)
                .help(tr("Float: the pinned panel floats at its content height. Full height: it fills the whole side of the screen.",
                         "Flutuante: o painel fixado flutua com a altura do conteúdo. Altura toda: ocupa a lateral inteira da tela."))
            }
            TextColorRow(color: model.textColor)
            Text(tr("Opacity", "Opacidade")).font(.system(size: 12))
            OpacityControls(value: model.opacity)
                .padding(.leading, 8)
            Toggle(tr("Open at login", "Abrir ao iniciar sessão"), isOn: LoginItem.binding(model))
                .toggleStyle(.checkbox)
            }
            group(.claude) { ClaudeConnectionRow(model: model) }
            group(.grafana) { MetricsExportSettings(model: model) }
            group(.updates) {
            Toggle(tr("Check for updates automatically", "Verificar atualizações automaticamente"),
                   isOn: model.autoCheckUpdates)
                .toggleStyle(.checkbox)
            HStack {
                Text(tr("Version ", "Versão ") + UpdateChecker.currentVersion)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(tr("Check for Updates…", "Verificar atualizações…")) { model.checkForUpdates() }
            }
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .padding(14)
        .frame(width: panelWidth, alignment: .leading)
        .onAppear { LoginItem.refresh() }
    }

    /// A group: its header, and its content when it's the open one.
    @ViewBuilder
    private func group<Content: View>(_ section: SettingsSection, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsGroupHeader(section: section, model: model)
            if model.settingsSection == section {
                VStack(alignment: .leading, spacing: 10) { content() }
                    .padding(.leading, 18)
                    .padding(.bottom, 4)
            }
        }
    }
}

/// Header pin button: a small panel with "Pin to left/right edge" and,
/// beside each, Float / Full to pin in that style right away.
private struct PinButton: View {
    let model: AppModel
    /// The page this (pinned) panel shows, if it's one column per page.
    var page: Int? = nil
    /// In an edge panel (Float / Full), not the menu under the icon.
    var isEdge = false
    @State private var open = false

    /// All pages pinned as columns: always full height, each its own edge.
    private var columns: Bool { Settings.pinAllPages && Settings.pageCount > 1 }

    var body: some View {
        Button {
            // Edge panel (one): the pin pins / unpins it in place; unpinned,
            // it stays open and closes on a click outside.
            if isEdge && !columns {
                model.togglePinKeepingOpen()
            } else {
                open.toggle()
            }
        } label: {
            Image(systemName: Settings.pinSide == nil ? "pin" : "pin.fill")
        }
        .buttonStyle(.borderless)
        .help(isEdge && !columns
              ? (Settings.pinSide != nil ? tr("Unpin (closes on a click outside)", "Desafixar (fecha ao clicar fora)")
                                         : tr("Pin (stays open)", "Fixar (fica aberto)"))
              : tr("Pin to screen edge", "Fixar na lateral da tela"))
        .popover(isPresented: $open, arrowEdge: .bottom) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                if columns {
                    Text(page.map { tr("Page ", "Página ") + Settings.pageTitle($0) } ?? tr("All pages", "Todas as páginas"))
                        .font(.system(size: 11, weight: .semibold)).gridCellColumns(2)
                }
                row(tr("Pin to left edge", "Fixar na lateral esquerda"), .left)
                row(tr("Pin to right edge", "Fixar na lateral direita"), .right)
                if columns {
                    Text(tr("With all pages pinned, every column is full height.",
                            "Com todas as páginas fixadas, cada coluna tem altura total."))
                        .font(.system(size: 10)).foregroundStyle(.secondary).gridCellColumns(2)
                }
                if Settings.pinSide != nil {
                    Divider().gridCellColumns(2)
                    Button(tr("Unpin", "Desafixar")) { choose(nil, full: Settings.pinFull) }
                        .buttonStyle(.borderless)
                }
            }
            .font(.system(size: 12))
            .padding(12)
            // The popover is its own window: don't inherit the panel's fading.
            .foregroundStyle(Color.primary)
            .environment(\.textOpacity, 1)
            .environment(\.graphicsOpacity, 1)
        }
    }

    private func row(_ label: String, _ side: PinSide) -> some View {
        GridRow {
            Text(label)
            HStack(spacing: 4) {
                if !columns { option(tr("Float", "Flutuante"), side: side, full: false) }
                option(tr("Full", "Altura toda"), side: side, full: true)
            }
        }
    }

    private func option(_ title: String, side: PinSide, full: Bool) -> some View {
        let current = Settings.pinSide != nil && Settings.side(forPage: page) == side
            && (columns || Settings.pinFull == full)
        return Button { choose(side, full: full) } label: {
            Text(title)
                .font(.system(size: 11, weight: current ? .semibold : .regular))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(current ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(full ? tr("The panel fills the whole side of the screen.", "O painel ocupa a lateral inteira da tela.")
                   : tr("The panel floats at its content height.", "O painel flutua com a altura do conteúdo."))
    }

    private func choose(_ side: PinSide?, full: Bool) {
        open = false
        if !columns {
            Settings.pinFull = full
            // Remember the choice as the icon's preferred mode, if pinned is.
            if side != nil { Settings.iconOpens = full ? "full" : "float" }
        }
        // Another page's column: only its own edge changes.
        if columns, let side, let page, page > 0, Settings.pinSide != nil {
            Settings.setSide(side, forPage: page)
            model.pagesChanged()
            return
        }
        model.pin(side)
    }
}

/// Text color of the panels: System, a few presets or any color.
private struct TextColorRow: View {
    @Binding var color: Color?

    private static let presets: [(String, Color)] = [
        ("White", .white), ("Black", .black),
        ("Green", Color(red: 0.35, green: 0.95, blue: 0.55)),
        ("Amber", Color(red: 1, green: 0.75, blue: 0.25)),
        ("Cyan", Color(red: 0.35, green: 0.85, blue: 1)),
        ("Pink", Color(red: 1, green: 0.5, blue: 0.8)),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("Text color", "Cor do texto")).font(.system(size: 12))
            HStack(spacing: 6) {
                Button(tr("System", "Sistema")) { color = nil }
                    .controlSize(.small)
                    .fixedSize()
                    .buttonStyle(.bordered)
                    .tint(color == nil ? .accentColor : nil)
                ForEach(Self.presets, id: \.0) { name, preset in
                    Button { color = preset } label: {
                        Circle().fill(preset)
                            .overlay(Circle().stroke(Color.primary.opacity(0.35), lineWidth: 0.5))
                            .overlay(Circle().stroke(Color.accentColor, lineWidth: 2).padding(-3)
                                .opacity(matches(preset) ? 1 : 0))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .help(name)
                }
                Button { showWheel.toggle() } label: {
                    Image(systemName: showWheel ? "chevron.up.circle" : "paintpalette")
                }
                .buttonStyle(.borderless)
                .help(tr("Color wheel", "Roda de cores"))
            }
            if showWheel {
                ColorWheel(color: Binding(get: { color ?? .white }, set: { color = $0 }))
                    .padding(.top, 4)
            }
        }
    }

    @State private var showWheel = false

    private func matches(_ preset: Color) -> Bool {
        guard let color, let a = NSColor(color).usingColorSpace(.sRGB),
              let b = NSColor(preset).usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) < 0.01 && abs(a.greenComponent - b.greenComponent) < 0.01
            && abs(a.blueComponent - b.blueComponent) < 0.01
    }
}

/// Hue/saturation wheel plus a brightness slider.
private struct ColorWheel: View {
    @Binding var color: Color
    private let size: CGFloat = 110

    var body: some View {
        let hsb = components
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                Circle().fill(AngularGradient(
                    colors: stride(from: 0.0, through: 1.0, by: 1.0 / 12).map {
                        Color(hue: 1 - $0, saturation: 1, brightness: 1)
                    },
                    center: .center, angle: .degrees(0)))
                Circle().fill(RadialGradient(colors: [.white, .white.opacity(0)],
                                             center: .center, startRadius: 0, endRadius: size / 2))
                Circle().fill(Color.black.opacity(1 - hsb.b))
                Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.5)
                // Current color marker.
                Circle().strokeBorder(Color.white, lineWidth: 2)
                    .background(Circle().fill(color))
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .offset(x: cos(-hsb.h * 2 * .pi) * hsb.s * size / 2,
                            y: sin(-hsb.h * 2 * .pi) * hsb.s * size / 2)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { pick($0.location, brightness: hsb.b) })

            VStack(alignment: .leading, spacing: 4) {
                Text(tr("Brightness", "Brilho")).font(.system(size: 11))
                Slider(value: Binding(get: { hsb.b },
                                      set: { color = Color(hue: hsb.h, saturation: hsb.s, brightness: $0) }),
                       in: 0.15...1)
                    .controlSize(.small).frame(width: 110)
            }
        }
    }

    private var components: (h: Double, s: Double, b: Double) {
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return (0, 0, 1) }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return (Double(h), Double(s), Double(b))
    }

    private func pick(_ point: CGPoint, brightness: Double) {
        let dx = point.x - size / 2, dy = point.y - size / 2
        let s = min(1, sqrt(dx * dx + dy * dy) / (size / 2))
        var hue = -atan2(dy, dx) / (2 * .pi)
        if hue < 0 { hue += 1 }
        color = Color(hue: hue, saturation: s, brightness: max(0.15, brightness))
    }
}

/// Where Sysbar gets Claude Code's limits: from Anthropic (automatic) and/or
/// from Claude Code's terminal status line.
private struct ClaudeConnectionRow: View {
    let model: AppModel
    @State private var connected = ClaudeUsageStore.isConnected()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ClaudeBetaNote()
            Toggle(tr("Fetch limits from Anthropic (every 5 min)", "Buscar limites na Anthropic (a cada 5 min)"),
                   isOn: Binding(get: { Settings.claudeFetch },
                                 set: { Settings.claudeFetch = $0; if $0 { model.fetchClaude() } }))
                .toggleStyle(.checkbox)
            Text(tr("Uses Claude Code's login from the Keychain (read with the same tool Claude Code uses, so macOS doesn't ask for a password) to ask api.anthropic.com for the 5-hour and weekly limits, like /usage does. An expired login is renewed and saved back in the Keychain only.",
                    "Usa o login do Claude Code no Chaves (lido com a mesma ferramenta que o Claude Code usa, então o macOS não pede senha) para consultar os limites de 5 horas e semanal em api.anthropic.com, como o /usage faz. Um login expirado é renovado e salvo de volta apenas no Chaves."))
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if Settings.claudeFetch {
                switch model.claudeFetchStatus {
                case .fetching: Text(tr("Fetching…", "Buscando…")).font(.system(size: 10.5))
                case .ok(let date):
                    Text(tr("Last fetched \(date.formatted(date: .omitted, time: .shortened))",
                            "Última busca \(date.formatted(date: .omitted, time: .shortened))"))
                        .font(.system(size: 10.5)).foregroundStyle(.green)
                case .failed(let message): Text(message).font(.system(size: 10.5)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                case .idle: EmptyView()
                }
            }
            ClaudeAccountsEditor(model: model)
            HStack(spacing: 8) {
                Text(tr("Terminal status line:", "Linha de status do terminal:")).font(.system(size: 10.5))
                Button(connected ? tr("Disconnect", "Desconectar") : tr("Connect", "Conectar")) {
                    do {
                        try connected ? ClaudeUsageStore.disconnect() : ClaudeUsageStore.connect()
                        error = nil
                    } catch let e {
                        error = e.localizedDescription
                    }
                    connected = ClaudeUsageStore.isConnected()
                }
                .controlSize(.small)
                .help(tr("Also records the limits Claude Code passes to its status line when you use it in a terminal (changes statusLine in ~/.claude/settings.json; Disconnect restores it).",
                         "Também registra os limites que o Claude Code passa à linha de status quando usado no terminal (muda o statusLine em ~/.claude/settings.json; Desconectar restaura)."))
            }
            if let error {
                Text(error).font(.system(size: 10)).foregroundStyle(.red).lineLimit(2)
            }
        }
        .onAppear { connected = ClaudeUsageStore.isConnected() }
    }
}

/// Names of the Claude Code accounts found, and how to add another one.
private struct ClaudeAccountsEditor: View {
    let model: AppModel
    @State private var newName = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let accounts = ClaudeUsageStore.accounts()
            if !accounts.isEmpty {
                Text(tr("Accounts (shown one under the other)", "Contas (mostradas uma embaixo da outra)"))
                    .font(.system(size: 11.5))
                ForEach(accounts, id: \.self) { account in
                    HStack(spacing: 6) {
                        Image(systemName: "person.crop.circle").font(.system(size: 11))
                        TextField(account.isEmpty ? tr("Main account", "Conta principal") : account,
                                  text: model.claudeAccountName(account))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 170)
                    }
                    .padding(.leading, 8)
                }
            }
            HStack(spacing: 6) {
                TextField(tr("New account name, e.g. work", "Nome da nova conta, ex.: trabalho"), text: $newName)
                    .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 170)
                Button(tr("Add account…", "Adicionar conta…")) {
                    error = ClaudeLogin.start(name: newName)
                    if error == nil { newName = "" }
                }
                .controlSize(.small)
                .disabled(ClaudeLogin.folderName(newName).isEmpty)
            }
            .padding(.leading, 8)
            Text(tr("Opens Terminal and starts Claude Code's login for that account. It shows a login link: copy it into the browser where that account is signed in. Then click Refresh.",
                    "Abre o Terminal e inicia o login do Claude Code para essa conta. Ele mostra um link de login: copie-o no navegador onde essa conta está logada. Depois clique em Atualizar."))
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.system(size: 10)).foregroundStyle(.red)
            }
        }
    }
}

/// Logs in another Claude Code account: its own config folder
/// (~/.claude-<name>) and `claude auth login`, run in Terminal so the login
/// link can be copied into any browser.
enum ClaudeLogin {
    static func folderName(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// nil on success, else an error to show.
    static func start(name: String) -> String? {
        let folder = folderName(name)
        guard !folder.isEmpty else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        let claude = candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "claude"
        let script = """
        #!/bin/zsh
        export CLAUDE_CONFIG_DIR="$HOME/.claude-\(folder)"
        mkdir -p "$CLAUDE_CONFIG_DIR"
        echo "Sysbar: logging in the Claude account '\(name)' (config: $CLAUDE_CONFIG_DIR)."
        echo "Copy the login link below into the browser where that account is signed in."
        echo
        '\(claude)' auth login
        echo
        echo "Done. Back in Sysbar, click Refresh in the Claude section. You can close this window."
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sysbar-claude-login-\(folder).command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            return error.localizedDescription
        }
        return NSWorkspace.shared.open(url) ? nil : tr("Couldn't open Terminal.", "Não foi possível abrir o Terminal.")
    }
}

/// [1] [2] … (or the page names) under the header.
private struct PageTabs: View {
    let model: AppModel
    let fixedPage: Int?

    var body: some View {
        HStack(spacing: 6) {
            if let fixedPage {
                Text(Settings.pageTitle(fixedPage)).font(.system(size: 11, weight: .semibold))
            } else {
                ForEach(0..<Settings.pageCount, id: \.self) { page in
                    let selected = min(model.currentPage, Settings.pageCount - 1) == page
                    Button { model.currentPage = page } label: {
                        Text(Settings.pageTitle(page))
                            .font(.system(size: 11, weight: selected ? .semibold : .regular))
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(Capsule().fill(selected ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}

/// Settings › Dashboard: pages, their names, the page of each section, and
/// whether pinning shows the main page or every page.
private struct PagesSettings: View {
    let model: AppModel

    /// Sections grouped by page in tab order, then "Both/All", then hidden;
    /// within a group, the order they appear in the panel.
    private var sortedKinds: [SystemStatKind] {
        func rank(_ kind: SystemStatKind) -> Int {
            let page = Settings.page(of: kind)
            if page == Settings.allPages { return Settings.pageCount }
            if page < 0 { return Settings.pageCount + 1 }
            return page
        }
        let order = Settings.sectionOrder
        return order.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Stepper(value: model.pageCount, in: 1...6) {
                Text(tr("Pages: \(Settings.pageCount)", "Páginas: \(Settings.pageCount)")).font(.system(size: 12))
            }
            if Settings.pageCount > 1 {
                ForEach(0..<Settings.pageCount, id: \.self) { page in
                    HStack(spacing: 6) {
                        Text("\(page + 1)").font(.system(size: 11).monospacedDigit()).frame(width: 14)
                        TextField(tr("Name (optional)", "Nome (opcional)"), text: model.pageName(page))
                            .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 140)
                        Button { model.movePage(page, by: -1) } label: { Image(systemName: "chevron.up") }
                            .disabled(page == 0)
                            .help(tr("Move page up (left in the tabs)", "Mover página para cima (à esquerda nas abas)"))
                        Button { model.movePage(page, by: 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(page == Settings.pageCount - 1)
                            .help(tr("Move page down (right in the tabs)", "Mover página para baixo (à direita nas abas)"))
                    }
                    .buttonStyle(.borderless)
                    .padding(.leading, 8)
                }
            }
            Text(tr("Each section: hidden, or the page it's on.", "Cada seção: oculta, ou a página onde aparece."))
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                ForEach(sortedKinds, id: \.self) { kind in
                    GridRow {
                        Text(kind.detailTitle).font(.system(size: 12))
                        Picker("", selection: model.sectionPage(kind)) {
                            Text(tr("Hidden", "Oculta")).tag(-1)
                            ForEach(0..<Settings.pageCount, id: \.self) { page in
                                Text(tr("Page ", "Página ") + Settings.pageTitle(page)).tag(page)
                            }
                            if Settings.pageCount > 1 {
                                Text(Settings.pageCount == 2 ? tr("Both", "Ambas") : tr("All pages", "Todas"))
                                    .tag(Settings.allPages)
                            }
                        }
                        .labelsHidden().controlSize(.small).frame(width: 130)
                    }
                }
            }
            .padding(.leading, 8)
            if Settings.pageCount > 1 {
                Text(tr("Pin", "Fixar")).font(.system(size: 12))
                Picker("", selection: model.pinAllPages) {
                    Text(tr("Main page only", "Só a página principal")).tag(false)
                    Text(tr("All pages", "Todas as páginas")).tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .padding(.leading, 8)
                Text(tr("All pages: each page is pinned as its own full-height column; choose each page's edge with its 📌.",
                        "Todas as páginas: cada página vira uma coluna fixada de altura total; escolha a lateral de cada uma no 📌 dela."))
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Prometheus /metrics endpoint for Grafana.
private struct MetricsExportSettings: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(tr("Export metrics (/metrics)", "Exportar métricas (/metrics)"), isOn: model.metricsExport)
                .toggleStyle(.checkbox)
            if Settings.metricsExport {
                let addresses = MetricsExporter.addresses()
                let selected = Settings.metricsListen
                Picker("", selection: model.metricsListen) {
                    ForEach(addresses, id: \.key) { Text($0.title).tag($0.key) }
                    if !addresses.contains(where: { $0.key == selected }) {
                        // The saved choice isn't connected now; keep it selectable.
                        Text(selected == "tailscale" ? "Tailscale" : selected.replacingOccurrences(of: "if:", with: "")
                             + tr(" (not connected)", " (desconectada)")).tag(selected)
                    }
                }
                .labelsHidden()
                .padding(.leading, 8)
                .help(tr("Where Prometheus can read it from.", "Por onde o Prometheus pode ler."))
                HStack(spacing: 6) {
                    Text(tr("Port", "Porta"))
                    TextField("", value: model.metricsPort, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).frame(width: 56)
                }
                .padding(.leading, 8)
                if addresses.first(where: { $0.key == selected })?.kind == .local {
                    Label(tr("Anyone on this network can read these metrics (there's no password). Avoid it on public Wi-Fi.",
                             "Qualquer pessoa nesta rede pode ler estas métricas (não há senha). Evite em Wi-Fi público."),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 8)
                }
                if !model.metricsStatus.isEmpty {
                    HStack(spacing: 4) {
                        Text(model.metricsStatus)
                            .font(.system(size: 11).monospaced())
                            .foregroundStyle(model.metricsStatus.hasPrefix("http") ? Color.primary : Color.red)
                            .textSelection(.enabled)
                            .lineLimit(2)
                        if model.metricsStatus.hasPrefix("http") {
                            Button { NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(model.metricsStatus, forType: .string)
                            } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.borderless)
                                .help(tr("Copy the address", "Copiar o endereço"))
                        }
                    }
                    .padding(.leading, 8)
                }
                Text(tr("No password: only what can reach the chosen address can read it (never all interfaces). Names follow node_exporter, so its Grafana dashboards work; Sysbar-only metrics start with sysbar_.",
                        "Sem senha: só quem alcança o endereço escolhido consegue ler (nunca todas as interfaces). Os nomes seguem o node_exporter, então os dashboards dele funcionam no Grafana; as métricas só do Sysbar começam com sysbar_."))
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
