import AppKit

// A deferred focus notification must never dismiss a newly reopened panel.
struct PanelPresentation {
    private(set) var id: UUID?
    mutating func begin() { id = UUID() }
    mutating func end() { id = nil }

    func shouldDismiss(_ request: UUID, active: Bool, key: Bool, dialog: Bool, authenticating: Bool) -> Bool {
        id == request && !dialog && !authenticating && (!active || !key)
    }
}

enum PanelAppearance: String, CaseIterable {
    case system, light, dark
    static let key = "panelAppearance"

    init(preference: String?) {
        self = preference.flatMap(Self.init(rawValue:)) ?? .system
    }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var overrideName: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }
}

enum PanelLayout {
    static let defaultOpacity = 0.90
    static let opacityRange = 0.20...1.0
    static let opacityKey = "panelBackgroundOpacity"
    static let cornerRadius: CGFloat = 28

    static func opacity(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return defaultOpacity }
        return min(opacityRange.upperBound, max(opacityRange.lowerBound, value))
    }

    // Return a fixed label. SwiftUI's relative date style refreshes every second.
    static func timeLabel(_ date: Date, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> String {
        let value = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        if calendar.isDate(date, inSameDayAs: now) {
            return String(format: "%02d:%02d", value.hour ?? 0, value.minute ?? 0)
        }
        let monthDay = "\(value.month ?? 1)月\(value.day ?? 1)日"
        if let year = value.year, year != calendar.component(.year, from: now) {
            return "\(year)年" + monthDay
        }
        return monthDay
    }

    // Store the fraction of available travel, so a display or Dock change
    // never strands the top drag area outside the visible screen.
    static func position(of frame: CGRect, in screen: CGRect) -> [Double] {
        func fraction(_ distance: CGFloat, _ span: CGFloat) -> Double {
            span > 0 ? min(1, max(0, distance / span)) : 0.5
        }
        return [fraction(frame.minX - screen.minX, screen.width - frame.width),
                fraction(frame.minY - screen.minY, screen.height - frame.height)]
    }

    static func frame(in screen: CGRect, position: [Double]?) -> CGRect {
        let w = min(830, max(1, screen.width - 24))
        let h = min(566, max(1, screen.height - 24))
        func ratio(_ index: Int) -> CGFloat {
            guard let position, position.count == 2, position[index].isFinite else { return 0.5 }
            return min(1, max(0, position[index]))
        }
        return CGRect(x: (screen.minX + (screen.width - w) * ratio(0)).rounded(),
                      y: (screen.minY + (screen.height - h) * ratio(1)).rounded(),
                      width: w, height: h)
    }
}
