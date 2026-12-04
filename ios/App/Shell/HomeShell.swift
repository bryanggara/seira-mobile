import CompanionCore
import SwiftUI

enum HomeTab: String, CaseIterable, Hashable {
    case chats, inbox, automations

    var title: LocalizedStringKey {
        switch self {
        case .chats: "Chats"
        case .inbox: "Inbox"
        case .automations: "Automations"
        }
    }

    var symbol: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right"
        case .inbox: "tray"
        case .automations: "clock.arrow.circlepath"
        }
    }
}

enum HomeRoute: Hashable {
    case search
    case settings
    case teamMap
    case departmentMemory
    case computers
    case botProfiles
}

struct HomeTopBar: View {
    let profileName: String
    let needsYou: Bool
    let openMenu: () -> Void
    let openSeira: () -> Void
    let openProfile: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: openMenu) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.seiraInk)
                    .frame(width: 48, height: 48)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassCapsule()
            .accessibilityLabel("Menu")
            .accessibilityIdentifier("home-menu")

            Spacer(minLength: 0)

            Button(action: openSeira) {
                seiraFace
                    .frame(width: 48, height: 48)
                    .contentShape(Circle())
            }
                .buttonStyle(.plain)
                .glassCapsule()
                .accessibilityLabel(needsYou ? "Updates, a decision is waiting" : "Updates")
                .accessibilityIdentifier("updates-button")

            Spacer(minLength: 0)

            Button(action: openProfile) {
                ProfileAvatar(name: profileName, size: 40)
                    .frame(width: 48, height: 48)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("home-profile")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .frame(minHeight: 56)
    }

    private var seiraFace: some View {
        ZStack(alignment: .topTrailing) {
            SeiraMark(size: 26)
                .colorMultiply(needsYou ? Color.seiraWarn : Color.white)
            if needsYou {
                Circle()
                    .fill(Color.seiraWarn)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(Color.seiraS1, lineWidth: 2))
                    .offset(x: 4, y: -4)
            }
        }
    }
}

/// The floating tab bar of the home screen, with search beside it. A drag
/// along the bar moves the selection with the finger and commits on release.
struct HomeTabBar: View {
    @Binding var tab: HomeTab
    let inboxCount: Int
    let openSearch: () -> Void

    @GestureState private var lensX: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let height: CGFloat = 60
    private static let inset: CGFloat = 4

    var body: some View {
        HStack(spacing: 10) {
            tabs
            GlassButton(systemImage: "magnifyingglass", size: Self.height, action: openSearch)
                .accessibilityLabel("Search chats and bots")
                .accessibilityIdentifier("home-search")
        }
        .frame(maxWidth: 440)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
    }

    private var tabs: some View {
        GeometryReader { proxy in
            let cell = (proxy.size.width - Self.inset * 2) / CGFloat(HomeTab.allCases.count)
            let shown = highlighted(cell: cell)
            ZStack(alignment: .leading) {
                HomeTabLens(lifted: lensX != nil)
                    .frame(width: cell, height: Self.height - Self.inset * 2)
                    .offset(x: lensX ?? Self.inset + cell * CGFloat(index(of: tab)))
                items(shown: shown)
            }
            .frame(width: proxy.size.width, height: Self.height)
            .contentShape(Capsule())
            .highPriorityGesture(drag(cell: cell))
            .animation(motion, value: lensX)
            .animation(motion, value: tab)
            .onValueChange(of: shown) { _ in Haptics.selection() }
        }
        .frame(height: Self.height)
        .glassCapsule(interactive: false)
    }

    private func items(shown: HomeTab) -> some View {
        HStack(spacing: 0) {
            ForEach(HomeTab.allCases, id: \.self) { item in
                Button { tab = item } label: {
                    label(for: item, selected: item == shown)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tab-\(item.rawValue)")
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
        }
        .padding(.horizontal, Self.inset)
    }

    private var motion: Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.74)
    }

    private func index(of item: HomeTab) -> Int {
        HomeTab.allCases.firstIndex(of: item) ?? 0
    }

    private func clampedX(_ location: CGFloat, cell: CGFloat) -> CGFloat {
        let last = Self.inset + cell * CGFloat(HomeTab.allCases.count - 1)
        return min(max(location - cell / 2, Self.inset), last)
    }

    private func item(at x: CGFloat, cell: CGFloat) -> HomeTab {
        guard cell > 0 else { return tab }
        let index = Int(((x - Self.inset) / cell).rounded())
        return HomeTab.allCases[min(max(index, 0), HomeTab.allCases.count - 1)]
    }

    private func highlighted(cell: CGFloat) -> HomeTab {
        guard let lensX else { return tab }
        return item(at: lensX, cell: cell)
    }

    private func drag(cell: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($lensX) { value, state, _ in
                state = clampedX(value.location.x, cell: cell)
            }
            .onEnded { value in
                tab = item(at: clampedX(value.location.x, cell: cell), cell: cell)
            }
    }

    private func label(for item: HomeTab, selected: Bool) -> some View {
        let tint: Color = selected ? .seiraAccFg : .seiraInk
        let scale: CGFloat = selected && lensX != nil ? 1.12 : 1
        return VStack(spacing: 2) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: item.symbol)
                    .font(.system(size: 20, weight: .medium))
                    .frame(height: 24)
                if item == .inbox, inboxCount > 0 { badge }
            }
            Text(item.title)
                .font(.seira(11, .medium, relativeTo: .caption2))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
        .foregroundStyle(tint)
        .scaleEffect(scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private var badge: some View {
        Text(verbatim: inboxCount > 99 ? "99+" : "\(inboxCount)")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.seiraOnAcc)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(Color.seiraAcc, in: Capsule())
            .offset(x: 12, y: -4)
            .accessibilityLabel("\(inboxCount) waiting")
    }
}

/// The selection of the tab bar. It grows while a finger drags it.
private struct HomeTabLens: View {
    let lifted: Bool

    var body: some View {
        Capsule()
            .fill(Color.seiraInk.opacity(lifted ? 0.06 : 0.10))
            .modifier(HomeTabLensGlass(lifted: lifted))
            .scaleEffect(x: lifted ? 1.1 : 1, y: lifted ? 1.24 : 1)
            .accessibilityHidden(true)
    }
}

private struct HomeTabLensGlass: ViewModifier {
    let lifted: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(lifted ? .clear : .identity, in: Capsule())
        } else {
            content.overlay(Capsule().strokeBorder(Color.seiraLine2, lineWidth: lifted ? 1 : 0))
        }
    }
}

struct HomeDrawer: View {
    @EnvironmentObject private var session: Session
    let name: String
    let close: () -> Void
    let select: (HomeRoute) -> Void

    static let width: CGFloat = 308

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ProfileAvatar(name: name, size: 40)
                Text(verbatim: name)
                    .font(.seira(17, .semibold, relativeTo: .headline))
                    .foregroundStyle(Color.seiraInk)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 16)

            item("Team map", symbol: "point.3.connected.trianglepath.dotted", route: .teamMap)
            if session.canAdminister {
                item("Department memory", symbol: "brain", route: .departmentMemory)
            }
            item("Computers", symbol: "desktopcomputer", route: .computers)
            item("Bot profiles", symbol: "person.crop.square", route: .botProfiles)
            item("Settings", symbol: "gearshape", route: .settings)
            Spacer(minLength: 0)
        }
        .frame(width: Self.width, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.seiraS1.ignoresSafeArea())
        .accessibilityIdentifier("home-drawer")
    }

    private func item(_ title: LocalizedStringKey, symbol: String, route: HomeRoute) -> some View {
        Button {
            Haptics.selection()
            close()
            select(route)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 26)
                Text(title)
                    .font(.seira(16, .medium, relativeTo: .body))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.seiraInk)
            .padding(.horizontal, 20)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(HomeRowButtonStyle())
    }
}

/// The side drawer over the home screen. The main layer slides right and
/// dims while the drawer is open.
struct HomeDrawerLayer<Content: View>: View {
    @Binding var open: Bool
    let name: String
    let select: (HomeRoute) -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack(alignment: .leading) {
            content()
                .offset(x: open ? HomeDrawer.width : 0)
                .overlay { scrim }
            HomeDrawer(name: name, close: { open = false }, select: select)
                .offset(x: open ? 0 : -HomeDrawer.width)
                .allowsHitTesting(open)
                .accessibilityHidden(!open)
        }
        .seiraAnimation(SeiraMotion.slow, value: open)
    }

    @ViewBuilder private var scrim: some View {
        if open {
            Color.seiraScrim
                .contentShape(Rectangle())
                .onTapGesture { open = false }
                .accessibilityLabel("Close menu")
                .accessibilityAddTraits(.isButton)
        }
    }
}
