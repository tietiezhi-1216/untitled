import AppKit
import Carbon
import SwiftUI
import UniformTypeIdentifiers
import UntitledHost
import UntitledPluginSDK

extension XiaomiButtonBinding {
    var summary: String {
        switch action {
        case .shortcut: shortcut?.display ?? "选择快捷键"
        case .preset: XiaomiKeyPreset.byID[preset ?? "return"]?.name ?? "回车"
        case .pointer: (pointer ?? .click).rawValue
        case .scroll: (scroll ?? .pageDown).rawValue
        case .phrase: phrase?.isEmpty == false ? String(phrase!.prefix(18)) : "输入常用语"
        case .sequence: "组合动作 · \(steps?.count ?? 0) 步"
        case .openApplication: application?.split(separator: ".").last.map(String.init) ?? "选择应用"
        default: action.title
        }
    }
}

@MainActor func xiaomiSelectApplication() -> String? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.applicationBundle]
    panel.canChooseDirectories = false
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.prompt = "选择应用"
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    return Bundle(url: url)?.bundleIdentifier
}

struct XiaomiActionEditor: View {
    @Binding var binding: XiaomiButtonBinding
    let allowsSequence: Bool
    @ViewState private var shortcutError: String?
    @ViewState private var editsKeyboard = false
    @ViewState private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("动作", selection: Binding(get: { binding.action }, set: { action in
                binding = .init(action: action)
            })) {
                ForEach(XiaomiButtonAction.allCases.filter { allowsSequence || $0 != .sequence }) { Text($0.title).tag($0) }
            }
            switch binding.action {
            case .preset:
                Picker("键盘与系统操作", selection: choice(\.preset, "return")) {
                    ForEach(XiaomiKeyPreset.all) { Text($0.name).tag($0.id) }
                }
            case .shortcut: keyboard
            case .pointer:
                Picker("鼠标操作", selection: choice(\.pointer, .click)) {
                    ForEach(XiaomiPointerAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if [.up,.down,.left,.right].contains(binding.pointer) {
                    Stepper("每次移动 \(binding.distance ?? 25) 点", value: choice(\.distance, 25), in: 1...1000)
                }
            case .scroll:
                Picker("滚动操作", selection: choice(\.scroll, .pageDown)) {
                    ForEach(XiaomiScrollAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            case .openApplication:
                HStack {
                    Button("选择应用…") { if let id = xiaomiSelectApplication() { binding.application = id } }
                    if let id = binding.application { Text(id).lineLimit(1).foregroundStyle(.secondary) }
                }
                Picker("启动后", selection: choice(\.afterOpen, .activate)) {
                    ForEach(XiaomiAppLaunchAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if binding.afterOpen == .shortcut { keyboard }
            case .phrase:
                TextField("要输入的文字", text: $text, axis: .vertical).lineLimit(1...5)
                Button("保存常用语") { binding.phrase = text }.disabled(text == (binding.phrase ?? ""))
            default: EmptyView()
            }
        }
        .onChange(of: binding.phrase, initial: true) { _, value in text = value ?? "" }
        .popover(isPresented: $editsKeyboard) {
            XiaomiKeyboardPicker { binding.shortcut = $0; editsKeyboard = false }.padding(16)
        }
    }

    private var keyboard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ShortcutRecorder(hotKey: $binding.shortcut, error: $shortcutError, allowedInputs: ShortcutInputKind.keyboard)
                Button("屏幕键盘…") { editsKeyboard = true }
            }
            if let shortcutError { Text(shortcutError).font(.callout).foregroundStyle(.orange) }
        }
    }

    private func choice<T>(_ key: WritableKeyPath<XiaomiButtonBinding, T?>, _ fallback: T) -> Binding<T> {
        .init(get: { binding[keyPath: key] ?? fallback }, set: { binding[keyPath: key] = $0 })
    }
}

struct XiaomiKeyboardPicker: View {
    let select: (HotKey) -> Void
    @ViewState private var flags = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                ForEach([("⌘", cmdKey),("⌥", optionKey),("⌃", controlKey),("⇧", shiftKey)], id: \.0) { item in
                    Toggle(item.0, isOn: .init(get: { flags & item.1 != 0 }, set: { on in
                        if on { flags |= item.1 } else { flags &= ~item.1 }
                    })).toggleStyle(.button)
                }
            }
            Divider()
            ForEach(XiaomiKeyboardLayout.rows.indices, id: \.self) { row in
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 43), spacing: 4)], alignment: .leading, spacing: 3) {
                    ForEach(XiaomiKeyboardLayout.rows[row], id: \.1) { item in
                        Button(item.0) { select(.init(keyCode: UInt32(item.1), modifiers: UInt32(flags), key: item.0)) }
                            .font(.caption)
                    }
                }
            }
        }
        .frame(width: 480)
    }
}

struct XiaomiSequenceEditor: View {
    @Binding var binding: XiaomiButtonBinding
    @ViewState private var editing: Int?
    var body: some View {
        let steps = binding.steps ?? []
        VStack(alignment: .leading, spacing: 5) {
            ForEach(steps.indices, id: \.self) { index in
                HStack {
                    Button("\(index + 1). \(steps[index].summary)") { editing = index }
                    Spacer()
                    Button { var list = steps; list.swapAt(index, index - 1); binding.steps = list; editing = nil } label: { Image(systemName: "arrow.up") }
                        .disabled(index == 0).accessibilityLabel("步骤上移")
                    Button { var list = steps; list.remove(at: index); binding.steps = list; editing = nil } label: { Image(systemName: "minus.circle") }
                        .accessibilityLabel("移除步骤")
                }
                if editing == index {
                    XiaomiActionEditor(binding: .init(get: { (binding.steps ?? [])[safe: index] ?? .init(action: .disabled) }, set: { value in
                        var list = binding.steps ?? []
                        guard list.indices.contains(index) else { return }
                        list[index] = value
                        binding.steps = list
                    }), allowsSequence: false)
                    .padding(.leading)
                }
            }
            Button("添加步骤") { binding.steps = steps + [.init(action: .preset)]; editing = steps.count }.disabled(steps.count >= 12)
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
