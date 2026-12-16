import SwiftUI
import AppKit
// Use the property wrapper explicitly on Command Line Tools without the SwiftUI macro plug-in.
private typealias LocalState<T> = SwiftUI.State<T>

// Restrict manual window movement to the grip so the search field, selectable
// text and sliders retain their native drag gestures.
private struct WindowGrip: NSViewRepresentable {
    final class GripView: NSView {
        private var offset: NSPoint?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) {
            offset = event.locationInWindow
            NSCursor.closedHand.set()
        }
        override func mouseDragged(with event: NSEvent) {
            guard let window, let offset else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            var frame = window.frame
            frame.origin = NSPoint(x: pointer.x - offset.x, y: pointer.y - offset.y)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) {
                let area = screen.visibleFrame
                frame.origin.y = min(area.maxY - frame.height, max(area.minY + bounds.height - frame.height, frame.minY))
            }
            window.setFrameOrigin(frame.origin)
        }
        override func mouseUp(with event: NSEvent) {
            offset = nil
            window?.invalidateCursorRects(for: self)
        }
    }
    func makeNSView(context: Context) -> GripView {
        let grip = GripView()
        grip.toolTip = "拖动以移动窗口"
        grip.setAccessibilityLabel("拖动窗口")
        return grip
    }
    func updateNSView(_ nsView: GripView, context: Context) {}
}

// Standard AppKit material for the window. Liquid Glass is reserved for controls.
private struct PanelBackdrop: NSViewRepresentable {
    let opacity: Double
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        let r = PanelLayout.cornerRadius
        let size = NSSize(width: 2 * r + 1, height: 2 * r + 1)
        let mask = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        mask.resizingMode = .stretch
        view.maskImage = mask
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.alphaValue = opacity
    }
}

struct ShelfView: View {
    @ObservedObject var m: Shelf
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(.secondary.opacity(0.48))
                .frame(width: 40, height: 4)
                .frame(maxWidth: .infinity, minHeight: 22)
                .overlay { WindowGrip() }
            switch m.page {
            case .locked: Unlock(m: m)
            case .history: History(m: m)
            case .settings: Preferences(m: m)
            }
            if !m.message.isEmpty {
                HStack {
                    Image(systemName: "info.circle.fill").foregroundStyle(.orange)
                    Text(m.message).font(.callout).lineLimit(2)
                    Spacer()
                    Button("关闭", systemImage: "xmark") { m.message = "" }.labelStyle(.iconOnly).buttonStyle(.plain)
                }.padding(.horizontal, 23).padding(.bottom, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: PanelLayout.cornerRadius, style: .circular)
            // 100% is the full-strength popover material, not a different paint layer.
            if reduceTransparency {
                shape.fill(Color(nsColor: .windowBackgroundColor.withAlphaComponent(1)))
            } else {
                PanelBackdrop(opacity: m.backgroundOpacity).allowsHitTesting(false)
            }
            shape.strokeBorder(.separator, lineWidth: contrast == .increased ? 1.5 : 0.5)
                .allowsHitTesting(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if m.autoPaste { m.refreshPasteAccess() }
            m.permission = NSPasteboard.general.accessBehavior
            if !m.busy { m.refreshTouch() }
        }
    }
}

private struct Unlock: View {
    @ObservedObject var m: Shelf
    @LocalState private var confirmEnrollment = false
    var body: some View {
        VStack(spacing: 17) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 86, height: 86)
            Text(m.busy ? "ClipShelf" : "记录已暂停").font(.title.weight(.semibold))
            if m.busy {
                ProgressView().controlSize(.small)
            } else if m.touchEnabled {
                Button("使用 Touch ID 解锁", systemImage: "touchid") { m.unlock(.touch) }
                    .buttonStyle(.glassProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                    .disabled(!m.touchAvailable)
                if !m.touchAvailable { Text("Touch ID 暂不可用").font(.callout) }
                Button("使用钥匙串恢复…") { m.unlock(.recover) }.buttonStyle(.link)
                    .help("通过系统身份验证后，读取原钥匙串密钥")
            } else {
                Button("使用钥匙串解锁",systemImage:"key.fill") { m.unlock(.login) }
                    .buttonStyle(.glassProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                if m.touchAvailable && !m.fresh {
                    Button("启用 Touch ID…", systemImage: "touchid") { confirmEnrollment = true }
                        .buttonStyle(.link)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("启用 Touch ID？", isPresented: $confirmEnrollment) {
            Button("取消", role: .cancel) {}
            Button("继续") { m.unlock(.enableTouch) }
        } message: {
            Text("首次设置要先读取原密钥，macOS 可能要求登录钥匙串密码。随后验证指纹。原钥匙串项目会保留用于恢复。")
        }
    }
}

private struct Thumbnail: View {
    let clip: Clip
    let side: Int
    let cache: ThumbnailCache
    @LocalState private var cg: CGImage?
    var body: some View {
        Group {
            if let image = cg ?? cache[clip.id, side] ?? cache[clip.id, ThumbnailCache.small] {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: clip.body.kind.icon).foregroundStyle(.secondary)
            }
        }
        .task(id: clip.id) {
            cg = cache[clip.id, side]
            guard cg == nil else { return }
            guard case .image(let data,_) = clip.body else { return }
            let n = side
            let worker = Task.detached(priority: .userInitiated) {
                Task.isCancelled ? nil : Imaging.thumbnail(data, maxSide: n)
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let result else { return }
            cache[clip.id, n] = result
            cg = result
        }
    }
}

private struct Row: View {
    let clip: Clip
    let cache: ThumbnailCache
    let active: Bool
    let index: Int
    @LocalState private var over = false
    private var tint: Color {
        switch clip.body.kind { case .text: return .blue; case .files: return .orange; case .image: return .teal }
    }
    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 9).fill(tint.opacity(0.12))
                if clip.body.kind == .image {
                    Thumbnail(clip: clip, side: ThumbnailCache.small, cache: cache).clipShape(.rect(cornerRadius: 8))
                } else {
                    Image(systemName: clip.body.kind.icon).font(.system(size: 16, weight: .medium)).foregroundStyle(tint)
                }
            }.frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(clip.title).font(.system(size: 15,weight: .medium)).foregroundStyle(.primary).lineLimit(1)
                HStack(spacing: 5) {
                    Text(clip.source).lineLimit(1)
                    Text("·")
                    Text(PanelLayout.timeLabel(clip.date))
                        .monospacedDigit().lineLimit(1).fixedSize()
                        .help(clip.date.formatted(date: .abbreviated, time: .standard))
                }.font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 1)
            if clip.pinned { Image(systemName: "pin.fill").foregroundStyle(.orange).font(.caption) }
            if index < 9 && (active || over) {
                Text("⌘" + String(index+1)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 10).frame(height: 56)
        .background(active ? Color.accentColor.opacity(0.20) : Color.primary.opacity(over ? 0.065 : 0), in: .rect(cornerRadius: 13))
        .contentShape(Rectangle()).onHover { over = $0 }
    }
}

private struct Preview: View {
    let clip: Clip
    let cache: ThumbnailCache
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                switch clip.body {
                case .text(let text):
                    ScrollView {
                        let prefix = text.prefix(16000)
                        Text(String(prefix)).font(.system(size: 15)).lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        if prefix.endIndex != text.endIndex { Text("预览已截断").font(.callout).help("复制或粘贴时使用全文") }
                    }
                case .image:
                    Thumbnail(clip: clip, side: ThumbnailCache.large, cache: cache)
                        .frame(maxWidth: .infinity,maxHeight: .infinity)
                    if !clip.ocr.isEmpty {
                        Text(clip.ocr).lineLimit(3).textSelection(.enabled).font(.body).foregroundStyle(.primary.opacity(0.85))
                    }
                case .files(let paths):
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(paths.indices, id: \.self) { i in
                                let url = URL(fileURLWithPath: paths[i], isDirectory: false)
                                Label {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(url.lastPathComponent).fontWeight(.medium).lineLimit(2)
                                        Text(url.deletingLastPathComponent().path).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                                    }
                                } icon: { Image(systemName: "doc.fill").foregroundStyle(.orange).font(.title2) }
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                Image(systemName: clip.body.kind.icon).accessibilityLabel(clip.body.kind.rawValue)
                Text(clip.date.formatted(date: .abbreviated, time: .shortened)).lineLimit(1)
                Spacer()
                if case .files(let paths) = clip.body { Text("\(paths.count) 个项目") }
                else { Text(ByteCountFormatter.string(fromByteCount: Int64(clip.body.size), countStyle: .file)) }
            }.font(.callout).foregroundStyle(.secondary)
        }
        .padding(17).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.primary.opacity(0.045), in: .rect(cornerRadius: 17))
        .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(.separator, lineWidth: 0.5).allowsHitTesting(false) }
    }
}

// Select on mouse-down instead of waiting for a competing double-tap recognizer.
// AppKit supplies the user's double-click timing. Pass other events to SwiftUI.
private struct RowInteraction: NSViewRepresentable {
    let select: () -> Void
    let use: () -> Void
    final class Surface: NSView {
        var select: (() -> Void)?
        var use: (() -> Void)?
        override var mouseDownCanMoveWindow: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .leftMouseDown || event.type == .leftMouseUp || event.type == .leftMouseDragged,
                  !event.modifierFlags.contains(.control) else { return nil }
            return super.hitTest(point)
        }
        override func mouseDown(with event: NSEvent) { select?() }
        override func mouseUp(with event: NSEvent) {
            if event.clickCount == 2, bounds.contains(convert(event.locationInWindow, from: nil)) { use?() }
        }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.select = select
        view.use = use
    }
}

private struct PasteAccessButton: View {
    @ObservedObject var m: Shelf
    var body: some View {
        Button("授权辅助功能…") {
            m.requestPasteAccess()
            if m.needsPasteAccess,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
        .help("请允许当前版本的 ClipShelf 发送 ⌘V。未授权时仅复制。")
    }
}

private struct History: View {
    @ObservedObject var m: Shelf
    @FocusState private var typing: Bool
    private var bar: some View {
        HStack(spacing: 13) {
            Image(systemName: "magnifyingglass").font(.system(size: 21)).foregroundStyle(.secondary)
            TextField("搜索剪贴板", text: $m.query)
                .textFieldStyle(.plain).font(.system(size: 19)).focused($typing)
                .disableAutocorrection(true)
                .help("搜索文本、图片文字、文件名或来源")
            if !m.query.isEmpty {
                Button("清空",systemImage: "xmark.circle.fill") { m.query = ""; typing = true }.labelStyle(.iconOnly).buttonStyle(.plain)
            }
            Button("设置",systemImage: "gearshape") { m.page = .settings; m.message = "" }
                .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
                .foregroundStyle(.primary).help("设置 ⌘,")
        }.padding(.horizontal,22).padding(.bottom,14)
    }
    private var filters: some View {
        HStack(spacing: 10) {
            Picker("类型", selection: $m.filter) {
                Text("全部").tag(Kind?.none)
                ForEach(Kind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(Optional(kind)) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            Toggle(isOn: $m.onlyPinned) { Label("置顶",systemImage: "pin.fill") }.toggleStyle(.button)
            Spacer()
            if !m.shortcutOK {
                Button("快捷键冲突") { m.page = .settings }
            } else if m.captureFailed {
                Button("记录写入失败", systemImage: "exclamationmark.triangle") { m.page = .settings }
                    .foregroundStyle(.orange).help("请检查磁盘空间和写入权限，然后重新复制。")
            } else if m.permission == .ask || m.permission == .alwaysDeny {
                Button("允许读取剪贴板…") { m.page = .settings }
            } else {
                HistoryUsage(m: m).foregroundStyle(.secondary).font(.callout)
            }
        }.padding(.horizontal,21).padding(.bottom,12)
    }
    private func records(_ list: [Clip]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, clip in
                        Row(clip: clip, cache: m.thumbnails, active: m.selection == clip.id, index: i)
                            .overlay {
                                RowInteraction {
                                    if m.selection != clip.id { m.selection = clip.id }
                                    typing = true
                                } use: {
                                    if m.selection == clip.id { m.deliver?(clip, false) }
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(m.selection == clip.id ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { m.selection = clip.id }
                            .accessibilityAction(named: Text(m.primaryAction.rawValue)) { m.deliver?(clip, false) }
                            .contextMenu {
                                Button("复制") { m.deliver?(clip,true) }
                                Button(clip.pinned ? "取消置顶" : "置顶") { m.pin(clip) }
                                Divider()
                                Button("删除",role:.destructive) { m.delete(clip) }
                            }.id(clip.id)
                    }
                }.padding(.horizontal, 5)
            }.onChange(of: m.selection) { if let id = m.selection { proxy.scrollTo(id) } }
            .onChange(of: m.focus) { if let id = m.selection { proxy.scrollTo(id, anchor: .top) } }
        }
    }
    var body: some View {
        let list = m.visible
        VStack(spacing: 0) {
            bar
            filters
            if list.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: m.clips.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                        .font(.system(size: 34)).foregroundStyle(.primary.opacity(0.72))
                    Text(m.clips.isEmpty ? "暂无记录" : "无匹配结果").font(.title3.weight(.medium))
                }.frame(maxWidth:.infinity,maxHeight:.infinity).padding(.bottom, 56)
            } else {
                HStack(spacing: 10) {
                    GeometryReader { g in
                        HStack(spacing: 10) {
                            records(list).frame(width: g.size.width * 0.52)
                            if let clip = m.current { Preview(clip: clip, cache: m.thumbnails).id(clip.id) }
                        }
                    }
                }.padding(.leading,8).padding(.trailing,17).padding(.bottom,10)
            }
            if let clip = m.current, !list.isEmpty {
                Divider()
                HStack(spacing: 16) {
                    Button(clip.pinned ? "取消置顶" : "置顶",systemImage:clip.pinned ? "pin.slash" : "pin") { m.pin(clip) }
                        .labelStyle(.iconOnly).help(clip.pinned ? "取消置顶 ⌘P" : "置顶 ⌘P")
                    Button("删除",systemImage:"trash") { m.delete(clip) }.labelStyle(.iconOnly).help("删除 ⌘⌫")
                    Spacer()
                    if m.needsPasteAccess { PasteAccessButton(m: m) }
                    Button(m.primaryAction.rawValue + "  ↩") { m.deliver?(clip, false) }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        .help(m.needsPasteAccess ? "未授权时仅复制，请按 ⌘V 粘贴" :
                              m.autoPaste ? "粘贴到原应用 · 仅复制请按 ⌘C" : "复制后可按 ⌘V 粘贴")
                }.buttonStyle(.borderless).padding(.horizontal,21).frame(height:57)
            }
        }
        .onAppear { typing = true }
        .onChange(of: m.focus) { typing = true }
    }
}

private struct Preferences: View {
    @ObservedObject var m: Shelf
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @LocalState private var confirmDisable = false
    @LocalState private var pendingRetention: Retention?
    private var retentionChoice: Binding<Retention> {
        Binding(get: { m.retention }, set: { choice in
            guard choice != m.retention else { return }
            if choice.expired(in: m.clips, now: .now).isEmpty {
                m.setRetention(choice)
            } else {
                pendingRetention = choice
            }
        })
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("返回",systemImage:"chevron.left") { m.showHistory() }
                    .labelStyle(.iconOnly).buttonStyle(.glass).help("返回 Esc")
                Text("设置").font(.title2.weight(.semibold))
                Spacer()
                Button("暂停并锁定", systemImage: "pause.fill") { m.pauseAndLock() }
                    .buttonStyle(.bordered).help("解锁后继续记录")
            }.foregroundStyle(.primary).padding(.horizontal,20).padding(.bottom,12)
            Form {
                Section {
                    Picker("外观", selection: $m.appearance) {
                        ForEach(PanelAppearance.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }.pickerStyle(.segmented)
                    LabeledContent("背景不透明度") {
                        if reduceTransparency {
                            Text("系统已开启「降低透明度」")
                        } else {
                            Slider(value: $m.backgroundOpacity, in: PanelLayout.opacityRange, step: 0.05) {
                                Text("背景不透明度")
                            }.labelsHidden().frame(maxWidth: 240)
                            Text(m.backgroundOpacity, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit().frame(width: 49, alignment: .trailing)
                            Button("还原不透明度", systemImage: "arrow.counterclockwise") {
                                m.backgroundOpacity = PanelLayout.defaultOpacity
                            }.labelStyle(.iconOnly).help("还原为 90%")
                        }
                    }
                }
                Section {
                    LabeledContent("全局快捷键") {
                        Button(m.recording ? "按下组合键…" : m.shortcut.label) { m.recording.toggle() }
                            .help("按住至少两个修饰键，再按字母、数字、空格或 F 键。Esc 取消")
                        Button("还原快捷键", systemImage: "arrow.counterclockwise") { m.setShortcut(.standard) }
                            .labelStyle(.iconOnly).help("还原为 " + Shortcut.standard.label)
                    }
                    LabeledContent("自动粘贴") {
                        if m.needsPasteAccess { PasteAccessButton(m: m) }
                        Toggle("自动粘贴", isOn: $m.autoPaste).labelsHidden()
                            .onChange(of: m.autoPaste) { _, enabled in
                                if enabled { m.requestPasteAccess() }
                            }
                    }
                }
                Section {
                    LabeledContent("Touch ID 解锁") {
                        if m.busy {
                            ProgressView().controlSize(.small)
                        } else if m.touchEnabled {
                            if m.touchAvailable {
                                Button("重新绑定…") { m.unlock(.enableTouch) }
                            }
                            Button("停用…") { confirmDisable = true }
                        } else if m.touchAvailable {
                            Button("启用", systemImage: "touchid") { m.unlock(.enableTouch) }
                                .help("手动暂停或重启后用指纹解锁，保留原钥匙串项目用于恢复")
                        } else {
                            Text("当前不可用").foregroundStyle(.secondary)
                        }
                    }
                    Picker("历史保留期限", selection: retentionChoice) {
                        ForEach(Retention.allCases, id: \.self) { item in
                            Text(item.label).tag(item)
                        }
                    }.help("置顶记录不自动清理")
                    if m.permission == .ask || m.permission == .alwaysDeny {
                        LabeledContent("剪贴板权限") {
                            Button("设置为始终允许…") {
                                NSWorkspace.shared.open(URL(fileURLWithPath:"/System/Applications/System Settings.app"))
                            }.help("在系统设置中搜索「剪贴板」，为 ClipShelf 选择「始终允许」")
                        }
                    }
                    if m.captureFailed {
                        Label("上次记录写入失败，请检查磁盘空间和写入权限后重新复制。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    LabeledContent("历史记录") {
                        HistoryUsage(m: m)
                        Button("清除未置顶…", role: .destructive) { m.confirmClear = true }.disabled(!m.clips.contains { !$0.pinned })
                    }
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden)
        }
        .alert("更改历史保留期限？", isPresented: Binding(
            get: { pendingRetention != nil },
            set: { if !$0 { pendingRetention = nil } }
        ), presenting: pendingRetention) { choice in
            Button("取消", role: .cancel) {}
            Button("更改并清理", role: .destructive) { m.setRetention(choice) }
        } message: { choice in
            let count = choice.expired(in: m.clips, now: .now).count
            Text("改为 \(choice.label) 将立即删除 \(count) 条过期记录。置顶内容和原始文件会保留。")
        }
        .alert("清除全部未置顶记录？", isPresented: $m.confirmClear) {
            Button("取消",role:.cancel) {}
            Button("清除",role:.destructive) { m.clear() }
        } message: { Text("将永久删除这些历史记录。置顶内容和原始文件会保留。") }
        .alert("停用 Touch ID？", isPresented: $confirmDisable) {
            Button("取消", role: .cancel) {}
            Button("停用") { m.unlock(.disableTouch) }
        } message: {
            Text("将先验证原钥匙串密钥，再移除本机指纹解锁文件。历史记录和原密钥会保留。")
        }
    }
}

private struct HistoryUsage: View {
    @ObservedObject var m: Shelf

    var body: some View {
        let size = m.historyBytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(m.historyBytes), countStyle: .file)
        Text("共 \(m.clips.count) 条 · \(size)")
            .monospacedDigit()
            .help("全部已加载记录的加密文件大小，包含识别文字和元数据，不含原始文件。")
    }
}
