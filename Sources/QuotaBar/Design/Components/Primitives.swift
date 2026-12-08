import SwiftUI
import Synchronization

/// `.interactive` = live panel (ScrollView, Menu). `.snapshot` = ImageRenderer-safe
/// stand-ins (AppKit-backed controls render as placeholders offscreen).
/// `.snapshotFull` = snapshot without the scroll cap (review of every row).
enum PanelRenderMode: Sendable { case interactive, snapshot, snapshotFull }

extension EnvironmentValues {
    @Entry var panelRenderMode: PanelRenderMode = .interactive
    @Entry var panelNow: Date = .now
    /// The enclosing provider card's accent (set by `ProviderSection`).
    @Entry var providerAccent: ProviderAccent = Palette.neutralAccent
}

extension QuotaLevel {
    /// Bar fill: the provider accent while usable (healthy or low — low is carried by the amber
    /// number); crimson overrides it at critical.
    func fill(accent: ProviderAccent) -> LinearGradient {
        switch self {
        case .healthy, .low: accent.fill
        case .critical: Palette.criticalFill
        case .unknown: Palette.unknownFill
        }
    }

    var text: Color {
        switch self {
        case .low: Palette.lowText
        case .critical: Palette.criticalText
        default: Palette.textPrimary
        }
    }
}

/// Usage bar: remaining fill (visual clamp only) with an optional even-pace tick.
/// The tick sits where the fill would be at an even burn (1 − elapsed). Fill short of the
/// tick = burning faster than the clock. `width: nil` flexes to the offered width.
struct UsageBar: View {
    var remaining: Double?
    var pace: Double? = nil
    var width: CGFloat? = Metric.barWidth
    @Environment(\.providerAccent) private var accent

    var body: some View {
        let height = Metric.barHeight + Metric.paceTickOverhang * 2
        Group {
            if let width {
                bar(width: width)
                    .frame(width: width, height: height)
            } else {
                GeometryReader { geo in
                    bar(width: geo.size.width)
                        .frame(height: geo.size.height)
                }
                .frame(height: height)
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityHidden(true)
    }

    private func bar(width w: CGFloat) -> some View {
        let fraction = max(0, min(1, (remaining ?? 0) / 100))
        return ZStack(alignment: .leading) {
            Capsule().fill(Palette.track).frame(height: Metric.barHeight)
            Capsule()
                .fill(QuotaLevel(remaining: remaining).fill(accent: accent))
                .frame(width: fraction > 0 ? max(Metric.barHeight, w * fraction) : 0, height: Metric.barHeight)
            if let elapsed = pace {
                let x = w * (1 - elapsed)
                Capsule()
                    .fill(Palette.paceTick)
                    .frame(width: Metric.paceTickWidth, height: Metric.barHeight + Metric.paceTickOverhang * 2)
                    .offset(x: min(max(0, x - Metric.paceTickWidth / 2), w - Metric.paceTickWidth))
            }
        }
    }
}

/// Provider card surface: neutral lift over the shared panel glass, the provider accent wash and a
/// flat hairline. Reduce Transparency or Increase Contrast → the solid dynamic `cardFill`.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s + Space.xxs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CardSurface())
    }
}

/// No per-card blur: a neutral lift, the provider's accent wash fading out by mid-card, and one flat
/// hairline. Reduce Transparency or Increase Contrast → the solid `cardFill` (the wash is clear under HC).
struct CardSurface: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.providerAccent) private var accent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        let solid = reduceTransparency || contrast == .increased
        shape.fill(solid ? Palette.cardFill : Palette.cardGlassTint)
            .overlay(shape.fill(LinearGradient(colors: [accent.wash, .clear], startPoint: .top, endPoint: .center)))
            .overlay(shape.strokeBorder(Palette.cardStroke, lineWidth: Metric.cardStroke))
    }
}

/// The dominant number: "47" + smaller "%", level-coloured; "—" when unknown.
struct HeroValue: View {
    var remaining: Double?
    var body: some View {
        let level = QuotaLevel(remaining: remaining)
        Group {
            if remaining == nil {
                Text("—").font(TypeRole.heroUnit).foregroundStyle(Palette.textSecondary)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(Presenter.percent(remaining)).font(TypeRole.heroValue)
                    Text("%").font(TypeRole.heroUnit)
                }
                .foregroundStyle(level.text)
            }
        }
        .fixedSize()
        .accessibilityLabel(remaining == nil ? "Unknown" : "\(Presenter.percent(remaining)) percent left")
    }
}

/// Small neutral label chip (plan, window value, reset credits, until).
struct Chip<Label: View>: View {
    @ViewBuilder var label: Label
    var body: some View {
        label
            .font(TypeRole.chip)
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(RoundedRectangle(cornerRadius: Radius.chip).fill(Palette.chipFill))
            // Chips never ellipsize: the surrounding layout wraps or reflows instead.
            .fixedSize()
    }
}

extension Chip where Label == Text {
    init(_ text: String) { self.init { Text(text) } }
}

/// One row when every child fits at its ideal width within the offered width (and `maxRow`,
/// if set); otherwise one child per line, aligned leading or trailing. Used so chips and
/// secondary labels move to a second line instead of truncating.
struct RowOrStack: Layout {
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = Space.xs
    var maxRow: CGFloat? = nil

    struct Cache {
        var idealSizes: [CGSize] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(idealSizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
    }

    /// Empty children (e.g. a badge stack with no badges) take no space or gap.
    private func visible(_ subviews: Subviews, idealSizes: [CGSize]) -> [(LayoutSubview, CGSize)] {
        zip(subviews, idealSizes).filter { $0.1.width > 0 }
    }

    private func rowWidth(_ ideal: [CGSize]) -> CGFloat {
        ideal.map(\.width).reduce(0, +) + spacing * CGFloat(max(0, ideal.count - 1))
    }

    private func fitsRow(_ ideal: [CGSize], width: CGFloat?) -> Bool {
        rowWidth(ideal) <= min(width ?? .infinity, maxRow ?? .infinity)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let items = visible(subviews, idealSizes: cache.idealSizes)
        let ideal = items.map(\.1)
        if fitsRow(ideal, width: proposal.width) {
            return CGSize(width: rowWidth(ideal), height: ideal.map(\.height).max() ?? 0)
        }
        let sizes = items.map { $0.0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        return CGSize(width: sizes.map(\.width).max() ?? 0,
                      height: sizes.map(\.height).reduce(0, +) + Space.xxs * CGFloat(max(0, sizes.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        for (view, size) in zip(subviews, cache.idealSizes) where size.width <= 0 {
            view.place(at: bounds.origin, proposal: .zero)
        }
        let items = visible(subviews, idealSizes: cache.idealSizes)
        let ideal = items.map(\.1)
        if fitsRow(ideal, width: bounds.width) {
            let rowHeight = ideal.map(\.height).max() ?? 0
            var x = alignment == .trailing ? bounds.maxX - rowWidth(ideal) : bounds.minX
            for (view, size) in items {
                view.place(at: CGPoint(x: x, y: bounds.minY + (rowHeight - size.height) / 2),
                           proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            return
        }
        var y = bounds.minY
        for (view, _) in items {
            let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let x = alignment == .trailing ? bounds.maxX - size.width : bounds.minX
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height + Space.xxs
        }
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Palette.separator).frame(height: Metric.hairline) }
}

/// Borderless symbol button (SwiftUI-rendered, snapshot-safe).
struct IconButton: View {
    var symbol: String
    var label: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(Palette.textSecondary)
                .frame(width: Metric.iconButton, height: Metric.iconButton)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

enum Fmt {
    static func clock(_ date: Date, tz: TimeZone) -> String { formatter("HH:mm", tz).string(from: date) }
    static func day(_ date: Date, tz: TimeZone) -> String { formatter("d MMM", tz).string(from: date) }
    static func dayTime(_ date: Date, tz: TimeZone) -> String { formatter("d MMM HH:mm", tz).string(from: date) }

    /// "3h 12m", "2d 4h", "45m" — recomputed from timestamps on every render.
    static func duration(from now: Date, to date: Date) -> String {
        let s = max(0, Int(date.timeIntervalSince(now)))
        let d = s / 86_400, h = (s % 86_400) / 3_600, m = (s % 3_600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(max(m, 1))m"
    }

    /// "14:05" when on `now`'s calendar day, else "7 Nov 11:02".
    static func when(_ date: Date, now: Date, tz: TimeZone) -> String {
        calendar(for: tz).isDate(date, inSameDayAs: now) ? clock(date, tz: tz) : dayTime(date, tz: tz)
    }

    private static let calendars = Mutex<[String: Calendar]>([:])

    private static func calendar(for tz: TimeZone) -> Calendar {
        calendars.withLock { cache in
            if let existing = cache[tz.identifier] { return existing }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = tz
            cache[tz.identifier] = cal
            return cal
        }
    }

    /// DateFormatter is costly to create and these run per row on every body pass: cache one per (format, zone).
    /// NSCache is thread-safe itself; it is not Sendable-annotated, hence `nonisolated(unsafe)`.
    nonisolated(unsafe) private static let formatters = NSCache<NSString, DateFormatter>()

    private static func formatter(_ format: String, _ tz: TimeZone) -> DateFormatter {
        let key = "\(format)|\(tz.identifier)" as NSString
        if let cached = formatters.object(forKey: key) { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        f.dateFormat = format
        formatters.setObject(f, forKey: key)
        return f
    }
}
