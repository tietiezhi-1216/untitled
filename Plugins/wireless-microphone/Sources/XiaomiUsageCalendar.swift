import SwiftUI
import UntitledPluginSDK

struct XiaomiUsageCalendar: View {
    @ObservedObject var journal: WirelessMicrophoneJournal
    @ViewState private var selected = Date()
    private var calendar: Calendar { .autoupdatingCurrent }

    var body: some View {
        GroupBox("使用日历") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button { moveMonth(-1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("上个月")
                    Text(selected.formatted(.dateTime.year().month(.wide))).monospacedDigit()
                    Button { moveMonth(1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("下个月").disabled(calendar.isDate(selected, equalTo: .now, toGranularity: .month))
                    Spacer()
                    Button("今天") { selected = .now }
                }
                if let first = calendar.dateInterval(of: .month, for: selected)?.start,
                   let count = calendar.range(of: .day, in: .month, for: selected)?.count {
                    let leading = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 3) {
                        ForEach(0..<7, id: \.self) { index in
                            Text(calendar.shortStandaloneWeekdaySymbols[(calendar.firstWeekday - 1 + index) % 7])
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(0..<(leading + count), id: \.self) { index in
                            if index < leading {
                                Color.clear.frame(height: 24).accessibilityHidden(true)
                            } else if let day = calendar.date(byAdding: .day, value: index - leading, to: first) {
                                dayButton(day, number: index - leading + 1)
                            }
                        }
                    }
                }
                Text(summary(journal.usage(on: selected)))
                    .font(.callout).monospacedDigit().accessibilityLabel(selected.formatted(date: .abbreviated, time: .omitted) + "，" + summary(journal.usage(on: selected)))
            }.padding(6)
        }
    }

    private func moveMonth(_ step: Int) {
        guard let first = calendar.dateInterval(of: .month, for: selected)?.start,
              let newMonth = calendar.date(byAdding: .month, value: step, to: first) else { return }
        selected = newMonth
    }

    private func dayButton(_ day: Date, number: Int) -> some View {
        let usage = journal.usage(on: day)
        let activity = usage.keys.values.reduce(0,+) + usage.sessions
        let shade = activity > 0 ? min(0.18 + log2(Double(activity) + 1) / 11, 0.75) : 0.0
        return Button { selected = day } label: {
            Text(String(number)).monospacedDigit().frame(maxWidth: .infinity, minHeight: 24)
                .background(Color.accentColor.opacity(shade), in: RoundedRectangle(cornerRadius: 4))
                .overlay { if calendar.isDate(day, inSameDayAs: selected) { RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor) } }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(calendar.startOfDay(for: day) > .now)
            .accessibilityLabel(day.formatted(date: .abbreviated, time: .omitted) + "，" + summary(usage))
            .accessibilityAddTraits(calendar.isDate(day, inSameDayAs: selected) ? .isSelected : [])
    }

    private func summary(_ usage: XiaomiUsageDay) -> String {
        "按键 \(usage.keys.values.reduce(0,+)) 次　语音 \(usage.sessions) 次　收音 \(String(format: "%.1f", usage.seconds)) 秒"
    }
}
