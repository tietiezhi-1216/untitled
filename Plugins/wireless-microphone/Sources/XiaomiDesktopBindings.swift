import Carbon
import CryptoKit
import Foundation
import UntitledPluginSDK

struct XiaomiRememberedDevice: Codable, Identifiable {
    let id: String
    let name: String

    static func key(_ peripheral: UUID) -> String {
        Data(SHA256.hash(data: Data(peripheral.uuidString.utf8))).base64EncodedString()
    }
}

struct XiaomiMappingProfile: Codable, Identifiable {
    var id = UUID()
    var name: String
    var applications: [String] = []
    var buttons: [String: XiaomiButtonBindings]
}

struct XiaomiNamedAction: Codable, Identifiable {
    var id = UUID()
    var name: String
    var binding: XiaomiButtonBinding
}

enum XiaomiAppLaunchAction: String, Codable, CaseIterable {
    case activate = "仅打开应用", focus = "打开并聚焦输入框", shortcut = "打开并发送快捷键"
}

enum XiaomiPointerAction: String, Codable, CaseIterable {
    case up = "向上移动", down = "向下移动", left = "向左移动", right = "向右移动"
    case click = "单击", double = "双击", secondary = "右键单击"
}

enum XiaomiScrollAction: String, Codable, CaseIterable {
    case up = "向上滚动", down = "向下滚动", pageUp = "上一页", pageDown = "下一页"
    case halfUp = "上翻半页", halfDown = "下翻半页", top = "回到顶部", bottom = "到达底部"
}

struct XiaomiApplicationRule: Codable {
    var focusIdentifier: String?
    var focusRole: String?
    var scrollX: Double?
    var scrollY: Double?
}

struct XiaomiKeyPreset: Identifiable {
    let id: String, name: String
    let code: Int, flags: Int

    init(_ id: String, _ name: String, _ code: Int, _ flags: Int = 0) {
        self.id = id
        self.name = name
        self.code = code
        self.flags = flags
    }

    var hotKey: HotKey {
        .init(keyCode: UInt32(code), modifiers: UInt32(flags), key: name)
    }

    static let all: [Self] = [
        .init("return","回车",kVK_Return), .init("escape","退出",kVK_Escape), .init("tab","制表",kVK_Tab),
        .init("space","空格",kVK_Space), .init("delete","退格",kVK_Delete), .init("forwardDelete","向前删除",kVK_ForwardDelete),
        .init("send","⌘ 回车",kVK_Return,cmdKey), .init("newline","⇧ 回车",kVK_Return,shiftKey),
        .init("up","方向上",kVK_UpArrow), .init("down","方向下",kVK_DownArrow),
        .init("left","方向左",kVK_LeftArrow), .init("right","方向右",kVK_RightArrow),
        .init("copy","复制",kVK_ANSI_C,cmdKey), .init("paste","粘贴",kVK_ANSI_V,cmdKey),
        .init("search","聚焦搜索",kVK_Space,cmdKey), .init("cut","剪切",kVK_ANSI_X,cmdKey),
        .init("all","全选",kVK_ANSI_A,cmdKey), .init("undo","撤销",kVK_ANSI_Z,cmdKey),
        .init("redo","重做",kVK_ANSI_Z,cmdKey|shiftKey), .init("save","保存",kVK_ANSI_S,cmdKey),
        .init("find","查找",kVK_ANSI_F,cmdKey), .init("trash","移到废纸篓",kVK_Delete,cmdKey),
        .init("close","关闭窗口",kVK_ANSI_W,cmdKey), .init("quit","退出应用",kVK_ANSI_Q,cmdKey),
        .init("hide","隐藏应用",kVK_ANSI_H,cmdKey), .init("new","新建窗口",kVK_ANSI_N,cmdKey),
        .init("minimize","最小化",kVK_ANSI_M,cmdKey), .init("newTab","新建标签页",kVK_ANSI_T,cmdKey),
        .init("reopen","恢复标签页",kVK_ANSI_T,cmdKey|shiftKey),
        .init("previousTab","上个标签页",kVK_Tab,controlKey|shiftKey), .init("nextTab","下个标签页",kVK_Tab,controlKey),
        .init("window","切换窗口",kVK_ANSI_Grave,cmdKey), .init("switch","切换应用",kVK_Tab,cmdKey),
        .init("desktop","显示桌面",kVK_F3,cmdKey), .init("overview","调度中心",kVK_UpArrow,controlKey),
        .init("appWindows","应用窗口",kVK_DownArrow,controlKey), .init("context","上下文菜单",110),
        .init("spaceLeft","左侧桌面",kVK_LeftArrow,controlKey), .init("spaceRight","右侧桌面",kVK_RightArrow,controlKey),
        .init("lock","锁定屏幕",kVK_ANSI_Q,cmdKey|controlKey), .init("capture","系统截屏",kVK_ANSI_4,cmdKey|shiftKey),
        .init("previous","上一项",kVK_LeftArrow,cmdKey), .init("next","下一项",kVK_RightArrow,cmdKey)
    ]
    static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
}

enum XiaomiKeyboardLayout {
    static let rows: [[(String, Int)]] = [
        Array(zip((1...20).map { "F\($0)" }, [kVK_F1,kVK_F2,kVK_F3,kVK_F4,kVK_F5,kVK_F6,kVK_F7,kVK_F8,kVK_F9,kVK_F10,kVK_F11,kVK_F12,kVK_F13,kVK_F14,kVK_F15,kVK_F16,kVK_F17,kVK_F18,kVK_F19,kVK_F20])),
        Array(zip("1234567890-=".map(String.init), [18,19,20,21,23,22,26,28,25,29,27,24])),
        Array(zip("QWERTYUIOP[]\\".map(String.init), [12,13,14,15,17,16,32,34,31,35,33,30,42])),
        Array(zip("ASDFGHJKL;'".map(String.init), [0,1,2,3,5,4,38,40,37,41,39])),
        Array(zip("ZXCVBNM,./".map(String.init), [6,7,8,9,11,45,46,43,47,44])),
        [("空格",49),("回车",36),("Tab",48),("Esc",53),("⌫",51),("⌦",117),("Home",115),("End",119),("PgUp",116),("PgDn",121),("←",123),("↓",125),("↑",126),("→",124)],
        [("数字 0",82),("数字 1",83),("数字 2",84),("数字 3",85),("数字 4",86),("数字 5",87),("数字 6",88),("数字 7",89),("数字 8",91),("数字 9",92),("小数点",65),("数字 +",69),("数字 −",78),("数字 ×",67),("数字 ÷",75),("数字回车",76)],
        [("左 ⌘",55),("右 ⌘",54),("左 ⌥",58),("右 ⌥",61),("左 ⌃",59),("右 ⌃",62),("左 ⇧",56),("右 ⇧",60),("Fn",63)]
    ]
}
