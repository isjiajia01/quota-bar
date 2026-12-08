import SwiftUI

/// Panel template. Inputs: `PanelState` + refresh flag + hide-emails preference.
/// Local UI state: which providers' nearly-empty groups are open.
struct QuotaPanel: View {
    var state: PanelState
    var isRefreshing: Bool = false
    var hideEmails: Bool = false
    var actions = PanelActions()
    @State private var expanded: Set<String>
    @State private var presentationCache = PresentationCache()

    init(state: PanelState, isRefreshing: Bool = false, hideEmails: Bool = false,
         actions: PanelActions = PanelActions(), initiallyExpanded: Set<String> = []) {
        self.state = state
        self.isRefreshing = isRefreshing
        self.hideEmails = hideEmails
        self.actions = actions
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(state: state, isRefreshing: isRefreshing, hideEmails: hideEmails, actions: actions)
            Hairline()
            content
            Hairline()
            PanelFooter(action: actions.openMagpie)
                .padding(.vertical, Space.xs)
        }
        .frame(width: Metric.panelWidth)
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .loading:
            LoadingPlaceholder()
        case .empty:
            StateMessage(symbol: "tray", title: "No accounts yet",
                         detail: "Add an account in Magpie to see its quota here.",
                         actionTitle: "Open Magpie", action: actions.openMagpie)
        case .error(let issue):
            StateMessage(symbol: "bolt.horizontal.circle", title: "Can't reach Magpie",
                         detail: issue.detail, actionTitle: "Retry", action: actions.refresh)
        case .stale(let snapshot, _), .content(let snapshot):
            let resolved = presentationCache.resolve(accounts: snapshot.accounts, hideEmails: hideEmails)
            BoundedScroll {
                ProviderList(providers: resolved.providers, accents: resolved.accents, expanded: $expanded)
            }
        }
    }
}

/// Memoizes `Presenter.providers` and `Palette.accents` across view updates that do not change
/// the underlying accounts or email-hiding preference (e.g. `isRefreshing` toggles or disclosure).
@MainActor
private final class PresentationCache {
    private var lastAccounts: [Account]?
    private var lastHideEmails: Bool?
    private var cached: (providers: [ProviderVM], accents: [String: ProviderAccent]) = ([], [:])

    func resolve(accounts: [Account], hideEmails: Bool) -> (providers: [ProviderVM], accents: [String: ProviderAccent]) {
        if lastAccounts == accounts && lastHideEmails == hideEmails {
            return cached
        }
        let providers = Presenter.providers(from: accounts, hideEmails: hideEmails)
        let accents = Palette.accents(for: providers.map(\.id))
        lastAccounts = accounts
        lastHideEmails = hideEmails
        cached = (providers, accents)
        return cached
    }
}

struct ProviderList: View {
    var providers: [ProviderVM]
    var accents: [String: ProviderAccent]
    @Binding var expanded: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            ForEach(providers) { provider in
                ProviderSection(provider: provider, accent: accents[provider.id] ?? Palette.neutralAccent, isExpanded: Binding(
                    get: { expanded.contains(provider.id) },
                    set: { if $0 { expanded.insert(provider.id) } else { expanded.remove(provider.id) } }
                ))
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.m)
    }
}
