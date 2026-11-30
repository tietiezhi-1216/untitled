import Foundation
import UntitledPluginSDK

struct SingBoxNodeGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let tags: [String]
    let initial: String
    var selectable = true
}

struct SingBoxNodePlan {
    let groups: [SingBoxNodeGroup]
    private var config: [String: Any]

    /// Add a selector only for a flat configuration. Preserve the original default
    /// and leave explicit route rules, DNS, and configured groups untouched.
    init(configuration: Data, choices: [String: String] = [:]) throws {
        guard var config = try JSONSerialization.jsonObject(with: configuration) as? [String: Any],
              var outbounds = config["outbounds"] as? [[String: Any]], !outbounds.isEmpty else {
            throw PluginError.invalid("无法读取配置的出站节点。")
        }
        func tag(_ item: [String: Any], _ index: Int) -> String {
            (item["tag"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(index)
        }
        var groups: [SingBoxNodeGroup] = []
        var hasConfiguredSelector = false
        for i in outbounds.indices where outbounds[i]["type"] as? String == "selector" {
            hasConfiguredSelector = true
            let name = tag(outbounds[i], i)
            let tags = Self.unique(outbounds[i]["outbounds"] as? [String] ?? [])
            guard let first = tags.first else { continue }
            let saved = choices[name].flatMap { tags.contains($0) ? $0 : nil }
            let initial = saved ?? (outbounds[i]["default"] as? String).flatMap { tags.contains($0) ? $0 : nil } ?? first
            if let saved { outbounds[i]["default"] = saved }
            groups.append(.init(id: name, title: name, tags: tags, initial: initial))
        }
        if !hasConfiguredSelector {
            let endpoints = config["endpoints"] as? [[String: Any]] ?? []
            let all = Set(outbounds.enumerated().map { tag($0.element, $0.offset) } + endpoints.enumerated().map { tag($0.element, $0.offset) })
            let candidates = Self.unique(outbounds.enumerated().compactMap { index, item in
                guard let type = item["type"] as? String, type != "block", type != "dns" else { return nil }
                return tag(item, index)
            } + endpoints.enumerated().map { tag($0.element, $0.offset) })
            var route = config["route"] as? [String: Any] ?? [:]
            let original = (route["final"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag(outbounds[0], 0)
            if candidates.count > 1, all.contains(original) {
                var name = "untitled-node-selector"
                while all.contains(name) { name += "-" }
                let tags = Self.unique([original] + candidates)
                let selected = choices[name].flatMap { tags.contains($0) ? $0 : nil } ?? original
                outbounds.append(["type": "selector", "tag": name, "outbounds": tags, "default": selected,
                                  "interrupt_exist_connections": true])
                route["final"] = name
                config["route"] = route
                groups.append(.init(id: name, title: "默认出站", tags: tags, initial: selected))
            } else if let first = candidates.first {
                groups.append(.init(id: "untitled-readonly", title: "出站节点", tags: candidates, initial: first, selectable: false))
            }
        }
        config["outbounds"] = outbounds
        self.config = config
        self.groups = groups
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func encoded(for endpoint: SingBoxNodeEndpoint?, lan: SingBoxLANSession? = nil) throws -> Data {
        var output = config
        try lan?.addListener(to: &output)
        // Never reuse a controller, token, external UI or other experimental fields supplied in the raw JSON.
        output["experimental"] = endpoint.map { ["clash_api": ["external_controller": "127.0.0.1:\($0.port)", "secret": $0.secret]] }
        return try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
    }
}

struct SingBoxNodeRegion: Equatable {
    let flag: String
    let name: String

    // These are labels, not geolocation: never query an IP or send node names out to look them up.
    private static let labels: [(String, String, [String])] = [
        ("HK", "中国香港", ["香港", "hong kong"]), ("TW", "中国台湾", ["台湾", "臺灣", "taiwan"]),
        ("MO", "中国澳门", ["澳门", "澳門", "macao", "macau"]), ("CN", "中国", ["中国", "中國", "china"]),
        ("JP", "日本", ["日本", "东京", "東京", "大阪", "japan", "tokyo", "osaka"]),
        ("SG", "新加坡", ["新加坡", "狮城", "singapore"]), ("US", "美国", ["美国", "美國", "united states", "usa"]),
        ("KR", "韩国", ["韩国", "韓國", "首尔", "seoul", "korea"]), ("GB", "英国", ["英国", "英國", "伦敦", "london", "united kingdom", "uk"]),
        ("DE", "德国", ["德国", "德國", "法兰克福", "germany", "frankfurt"]), ("FR", "法国", ["法国", "法國", "巴黎", "france", "paris"]),
        ("CA", "加拿大", ["加拿大", "canada"]), ("AU", "澳大利亚", ["澳洲", "澳大利亚", "australia", "sydney"]),
        ("NL", "荷兰", ["荷兰", "荷蘭", "netherlands"]), ("IN", "印度", ["印度", "india"]),
        ("TH", "泰国", ["泰国", "泰國", "thailand"]), ("VN", "越南", ["越南", "vietnam"]),
        ("MY", "马来西亚", ["马来西亚", "馬來西亞", "malaysia"]), ("RU", "俄罗斯", ["俄罗斯", "俄羅斯", "russia"])
    ]

    static func infer(from tag: String) -> Self? {
        if let flag = tag.first(where: { char in
            char.unicodeScalars.count == 2 && char.unicodeScalars.allSatisfy { (0x1F1E6...0x1F1FF).contains($0.value) }
        }) {
            let code = String(String.UnicodeScalarView(flag.unicodeScalars.compactMap { Unicode.Scalar($0.value - 0x1F1E6 + 65) }))
            return .init(flag: String(flag), name: labels.first { $0.0 == code }?.1 ?? code)
        }
        let tokens = tag.split { !$0.isLetter && !$0.isNumber }
        let lower = tag.lowercased()
        let lowerTokens = lower.split { !$0.isLetter && !$0.isNumber }
        for (code, name, terms) in labels where tokens.contains(Substring(code)) || terms.contains(where: { term in
            if term.utf8.allSatisfy({ $0 < 128 }) {
                let word = term.split(separator: " ")
                return lowerTokens.indices.contains { lowerTokens[$0...].prefix(word.count).elementsEqual(word) }
            }
            return lower.contains(term)
        }) {
            let flag = String(String.UnicodeScalarView(code.unicodeScalars.compactMap { Unicode.Scalar($0.value - 65 + 0x1F1E6) }))
            return .init(flag: flag, name: name)
        }
        return nil
    }
}
