import SwiftUI
import ServiceManagement

// Launch-at-login, backed by the modern ServiceManagement API (macOS 13+). The
// main app registers itself as a login item — no helper bundle needed. Returns
// the resulting on/off state so the UI only flips when the OS actually agreed.
enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    @discardableResult
    static func setEnabled(_ want: Bool) -> Bool {
        do {
            if want { try SMAppService.mainApp.register() }
            else    { try SMAppService.mainApp.unregister() }
        } catch {
            NSSound.beep()   // e.g. the app isn't in /Applications yet
        }
        return enabled
    }
}

// Notch metrics are read live per-display (see updateNotchGeometry); these are
// only the size constants the layout adds on top of the measured notch.
enum IslandSize {
    static let collapsedW: CGFloat = 150   // fallback width on non-notch displays
    static let lipHeight: CGFloat = 15     // summary strip below the notch line
    static let tabCorner: CGFloat = 11
    static let gap: CGFloat = 7            // float gap between notch tab and card
    static let expandedW: CGFloat = 300
    static let cornerExpanded: CGFloat = 18
    // Narrowest the revealed lip may be, so the logo + two stats never clip on the
    // narrower Air notches. Wider notches (14"/16" MBP) keep their measured width.
    static let minRevealW: CGFloat = 176
}

// Has the pointer plainly left the island? Pure so the boundary rules are testable
// without a window: a frame we haven't measured yet (.zero) must never count as
// "left", or the backstop would retract the lip before the first layout lands.
func pointerHasLeft(_ pointer: CGPoint, windowFrame: CGRect) -> Bool {
    guard windowFrame.width > 1, windowFrame.height > 1 else { return false }
    return !windowFrame.contains(pointer)
}

@MainActor
final class IslandState: ObservableObject {
    @Published var expanded = false
    @Published var pinned = false
    // Real notch geometry of the active screen (points).
    @Published var hasNotch = false
    @Published var notchWidth: CGFloat = 185
    @Published var notchHeight: CGFloat = 32
    // Notched MacBook whose notch strip is blacked out (mirroring / a below-camera
    // resolution): no notch to hide in, so the tab sits flush on the top edge instead.
    @Published var flushTop = false
    // QA only: force the lip/card open for screenshots (TUI_PREVIEW=1).
    @Published var forceReveal = false
    // Live window frame in screen coordinates, kept current by AppDelegate.reposition().
    // Deliberately NOT @Published: it changes on every interpolated frame of a resize,
    // and its only reader is the hover backstop, which polls it rather than observing.
    var windowFrame: CGRect = .zero
    // One-shot launch greeting: the tab reveals, plays a loading bar, then settles.
    @Published var launching = false
    // One-shot milestone pulse: the tab reveals and glows when a new 10% band is hit.
    @Published var celebrating = false
    @Published var celebrateColor: Color = .white
}

struct IslandView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var state: IslandState
    var onQuit: () -> Void
    var onRefresh: () -> Void

    @State private var hovered = false
    @State private var launchBar: CGFloat = 0   // 0→1 fill for the launch loading bar
    @State private var didGreet = false
    @State private var milestoneDisplay = 0     // the number rendered — rolls old→new
    @State private var milestoneShow = false    // reveal state for the numeral
    @State private var pulseOn = false          // warning-tier halo throb
    @State private var pulseStrength: CGFloat = 0   // 0 none · 0.5 amber · 1 red
    @State private var milestoneLogo = "claude" // which provider's mark to showcase
    @State private var milestonePeriod = ""     // which limit the crossed % is for — "5h" / "7d"
    @State private var cardShown = false         // card opacity gate — animated apart from layout
    @State private var loginEnabled = false     // reflects SMAppService login-item state
    @State private var draggingTool: Tool?      // the row being drag-reordered, if any
    @State private var rowFrames: [Tool.ID: CGRect] = [:]   // each row's slot, for drag hit-testing

    // At rest the tab is exactly the measured notch so it disappears into it.
    private var restTabWidth: CGFloat { state.hasNotch ? state.notchWidth : IslandSize.collapsedW }
    // Reveal the summary lip when hovered or open; at rest it's just the notch.
    private var revealed: Bool { hovered || state.expanded || state.forceReveal || state.launching || state.celebrating }
    // When revealed, grow to at least minRevealW so content fits on narrow notches;
    // on wide notches this is a no-op (max keeps the measured width).
    private var tabWidth: CGFloat { revealed ? max(restTabWidth, IslandSize.minRevealW) : restTabWidth }
    // Flush-top: a thin sliver against the blacked-out notch strip, so at rest it reads
    // as part of that black band rather than covering the shared screen.
    private var baseTabHeight: CGFloat { state.hasNotch ? state.notchHeight : (state.flushTop ? 6 : 20) }
    private var tabHeight: CGFloat { baseTabHeight + (revealed ? IslandSize.lipHeight : 0) }

    var body: some View {
        // The tab is pinned to the top and drawn ON TOP; the card is a separate layer
        // that sits a tab+gap below it and just fades in place. Decoupling them means the
        // island never rides the card's layout animation — opening reads as the card
        // appearing beneath a fixed notch, not the whole thing rising up from below.
        ZStack(alignment: .top) {
            if state.expanded || cardShown {
                menuCard
                    .padding(.top, tabHeight + IslandSize.gap)
                    // Materialize by focus, not motion: the card fades up from a soft blur
                    // in place. No scale, no offset — nothing moves vertically, so it can't
                    // read as "coming from" any direction. The tab stays dead still.
                    .opacity(cardShown ? 1 : 0)
                    .blur(radius: cardShown ? 0 : 8)
            }
            notchTab
        }
        // Decouple the card's appearance from the layout: the card enters/leaves the
        // layout INSTANTLY (so the window snaps and the tab never rides an animated
        // resize — that resize is what made the island dip and rise, "coming from the
        // bottom"), and only its opacity is animated. The tab holds dead still.
        .onChange(of: state.expanded) { _, open in
            withAnimation(.easeOut(duration: open ? 0.34 : 0.2)) { cardShown = open }
            // Crossings detected while the card was open were parked, not lost — play
            // them now that the lip is free.
            if !open { store.resumeMilestones() }
        }
        .onHover { hovering in
            // Always keep `hovered` in sync — otherwise it sticks `true` after the
            // card closes and the lip never retracts until a second hover cycle.
            withAnimation(.spring(response: 0.30, dampingFraction: 0.52)) {
                hovered = hovering
            }
            // Leaving an open (unpinned) card collapses it back to the lip — unless a
            // row is mid-drag, where the pointer may briefly stray outside the bounds.
            if state.expanded && !hovering && !state.pinned && draggingTool == nil {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.7)) {
                    state.expanded = false
                }
            }
        }
        // Reliable exit backstop: the child row hover areas can make the plain
        // `.onHover` above miss its exit, leaving the lip stuck open. This fires a
        // definitive `.ended` when the pointer truly leaves, so we always retract.
        .onContinuousHover { phase in
            // Ignore exits while a row is being dragged — the drag owns the pointer.
            if case .ended = phase, draggingTool == nil {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.52)) {
                    hovered = false
                }
                if state.expanded && !state.pinned {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.7)) {
                        state.expanded = false
                    }
                }
            }
        }
        // Ground-truth backstop for a stuck lip.
        //
        // `hovered` comes from SwiftUI tracking areas, and this window resizes *because
        // of* hover — updateWindowSize() calls setFrame on every interpolated frame of
        // the reveal. Tracking areas rebuilt mid-resize can drop the exit, and then the
        // lip stays open with the pointer nowhere near it. The two handlers above are
        // both already patches on that same unreliable signal; this one doesn't trust it
        // at all and asks the OS where the pointer actually is.
        //
        // `.task(id:)` ties the poll's lifetime to the state it polices, so it starts on
        // reveal and is cancelled automatically on retract — nothing runs at rest.
        .task(id: hovered || state.expanded) {
            guard hovered || state.expanded else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                guard pointerHasLeft(NSEvent.mouseLocation, windowFrame: state.windowFrame),
                      draggingTool == nil          // a drag owns the pointer, even outside
                else { continue }
                if hovered {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.52)) {
                        hovered = false
                    }
                }
                // Pin means "keep the card open", not "keep the hover lift" — so the lip
                // retracts above either way, but only an unpinned card closes.
                if state.expanded && !state.pinned {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.7)) {
                        state.expanded = false
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Notch tab — invisible at rest (blends with the notch), reveals on hover

    private var notchTab: some View {
        ZStack(alignment: .bottom) {
            Color.black
            // The three lip contents are layered and cross-faded by explicit opacity
            // rather than swapped via if/else. An animated if/else lets SwiftUI
            // cross-fade the *outgoing* branch, so the hover stats used to bleed through
            // while the launch greeting was revealing. Gating each layer's opacity keeps
            // exactly one visible at a time — the hover lip is pinned off whenever a
            // greeting or milestone owns the tab.
            ZStack {
                // Hover: the top-ordered provider's mark + its headline stats.
                hoverLip
                    .opacity(revealed && !state.launching && !(state.celebrating && !state.expanded) ? 1 : 0)

                // Launch greeting: all three provider marks + the loading bar.
                HStack(spacing: 9) {
                    trioLogos(13)
                    launchLoadingBar
                }
                .opacity(state.launching ? 1 : 0)

                // Milestone: showcase the crossed number (yields to an open card).
                milestoneLip
                    .opacity(state.celebrating && !state.expanded && !state.launching ? 1 : 0)
            }
            .padding(.bottom, 2)
            .fixedSize()   // keep intrinsic width; tabWidth guarantees room (never clips)
            .frame(height: IslandSize.lipHeight)
            .opacity(revealed ? 1 : 0)
        }
        .frame(width: tabWidth, height: tabHeight)
        .clipShape(bottomRounded(IslandSize.tabCorner))
        // Warning-tier throb: a subtle size pulse only — no halo/glow. Gentle at
        // amber, a touch stronger at red. Only the numeral carries colour.
        .scaleEffect(pulseOn ? 1 + 0.035 * pulseStrength : 1, anchor: .top)
        // Morph: a brief squash-and-stretch gives the tab a soft, gel-like give as
        // it opens — layered on top of the hover scale.
        .scaleEffect(x: milestoneShow ? 1.0 : (state.celebrating ? 0.97 : 1.0),
                     y: milestoneShow ? 1.0 : (state.celebrating ? 1.05 : 1.0),
                     anchor: .top)
        // Tab lifts a touch on hover, but the lift is tied to `hovered` alone — NOT to
        // `expanded` — so clicking to open the card doesn't snap the tab back down. The
        // island stays put while the card unfolds beneath it.
        .scaleEffect(hovered ? 1.03 : 1.0, anchor: .top)
        .contentShape(Rectangle())
        .onTapGesture { state.expanded.toggle() }
        .onAppear(perform: playLaunchGreeting)
        .onReceive(store.$milestone.compactMap { $0 }) { playMilestone($0) }
    }

    // The three provider marks overlapping like linked rings. Each sits in a black
    // circular container that blends into the notch (a "hidden" container), so the
    // front chip cleanly cuts the one behind — a faint ring defines the overlap edge.
    private func trioLogos(_ size: CGFloat) -> some View {
        let d = size * 1.2   // chip diameter — hugs the logo tightly
        return HStack(spacing: -d * 0.42) {
            chip("claude", size, d).zIndex(3)
            chip("codex", size, d).zIndex(2)
            chip("opencode", size, d).zIndex(1)
        }
    }

    private func chip(_ key: String, _ size: CGFloat, _ d: CGFloat) -> some View {
        logo(key, size, onLight: false)
            .frame(width: d, height: d)
            .background(Circle().fill(Color.black))
            .clipShape(Circle())
    }

    // A glassy launch "loading" cue: a frosted track with a glossy white fill that
    // catches a top sheen and casts a soft luminous glow — Apple-style glassmorphism.
    private var launchLoadingBar: some View {
        let w: CGFloat = 92, h: CGFloat = 4
        return Capsule()
            .fill(.ultraThinMaterial)                                   // frosted glass track
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .frame(width: w, height: h)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(LinearGradient(                               // glossy fill
                        colors: [.white, .white.opacity(0.78)],
                        startPoint: .top, endPoint: .bottom))
                    .frame(width: w * launchBar, height: h)
                    .overlay(alignment: .top) {                         // top sheen highlight
                        Capsule()
                            .fill(LinearGradient(
                                colors: [.white.opacity(0.9), .clear],
                                startPoint: .top, endPoint: .center))
                    }
                    .clipShape(Capsule())
                    .shadow(color: .white.opacity(0.55), radius: 4)     // soft luminous glow
            }
    }

    // One-shot: settle in place, spring the lip open with a little overgrow while a
    // loading bar sweeps, then collapse back into the notch. Skips during QA preview,
    // and won't fight the user if they hover/click mid-greeting.
    private func playLaunchGreeting() {
        guard !didGreet, !state.forceReveal else { return }
        didGreet = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 320_000_000)
            withAnimation(.spring(response: 0.34, dampingFraction: 0.52)) { state.launching = true }
            withAnimation(.easeInOut(duration: 0.75)) { launchBar = 1 }
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            withAnimation(.spring(response: 0.40, dampingFraction: 0.72)) { state.launching = false }
            // Crossings detected during the greeting were parked (the greeting owns the
            // lip — see playMilestone's guard). Now that persisted buckets let the first
            // refresh fire real crossings, this is the common case at launch: let the
            // collapse settle, then hand the lip over.
            try? await Task.sleep(nanoseconds: 600_000_000)
            store.resumeMilestones()
        }
    }

    // The crossed number, front and centre. A tinted rounded numeral next to the
    // Claude mark; the numeral springs up from small (see playMilestone).
    private var milestoneLip: some View {
        HStack(spacing: 7) {
            logo(milestoneLogo, 11, onLight: false)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(milestoneDisplay)%")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(state.celebrateColor)
                    // The digits roll from the old band to the new one — Apple's native
                    // numeric morph — while the whole numeral eases in.
                    .contentTransition(.numericText(value: Double(milestoneDisplay)))
                // Which limit crossed — the 5 h session vs the 7 d weekly window — so a
                // "40%" pulse is never ambiguous about which ceiling it's climbing toward.
                if !milestonePeriod.isEmpty {
                    Text(milestonePeriod)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(state.celebrateColor.opacity(0.55))
                }
            }
            .scaleEffect(milestoneShow ? 1 : 0.7, anchor: .leading)
            .opacity(milestoneShow ? 1 : 0)
        }
    }

    // Short tag for which limit a milestone belongs to, matching the hover lip's
    // vocabulary: the rolling 5-hour session vs the 7-day weekly window.
    private func periodTag(_ label: String) -> String {
        let l = label.lowercased()
        if l.contains("5h") || l.contains("session") { return "5h" }
        if l.contains("week") { return "7d" }
        return ""
    }

    // Milestone tint: stays neutral white as usage climbs, and only turns warning
    // colours near the ceiling — no red until you're actually close to the limit.
    private func milestoneTint(_ pct: Double) -> Color {
        if pct >= 90 { return Color(red: 0.94, green: 0.33, blue: 0.31) }   // red
        if pct >= 80 { return Color(red: 0.96, green: 0.68, blue: 0.20) }   // amber
        return .white
    }

    // One-shot, Apple-motion style: the tab eases open, the number springs up into
    // place and holds, then everything settles back into the notch. No throb, no
    // repeat. Won't override an open card — the fresh number is already visible.
    private func playMilestone(_ event: MilestoneEvent) {
        // Card open (or QA reveal): the fresh number is already on screen, so don't fight
        // it — hand the crossing back to be replayed once the card closes. Opening the
        // card triggers a refresh, so this is the common case, and dropping it here is
        // what made real crossings vanish without ever being shown. The launch greeting
        // parks crossings the same way — persisted buckets mean the first refresh often
        // fires while the greeting still owns the lip, and the milestone layer is
        // invisible until `launching` clears (see playLaunchGreeting's hand-over).
        guard !state.expanded, !state.forceReveal, !state.launching else {
            Task { @MainActor in store.milestoneDeferred(event) }
            return
        }
        state.celebrateColor = milestoneTint(event.percent)
        milestoneLogo = event.logoKey
        milestonePeriod = periodTag(event.metricLabel)
        milestoneDisplay = event.from                                // start on the old band
        // Warning tiers get a throb: subtle at amber, stronger + doubled at red.
        pulseStrength = event.percent >= 90 ? 1.0 : (event.percent >= 80 ? 0.5 : 0)
        let pulseLegs = event.percent >= 90 ? 4 : 2                  // legs = 2 per full bloom
        Task { @MainActor in
            milestoneShow = false
            pulseOn = false
            // Rubbery open: a bouncy spring lets the width overshoot and settle.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.58)) { state.celebrating = true }
            try? await Task.sleep(nanoseconds: 150_000_000)          // lip morphs open
            withAnimation(.spring(response: 0.46, dampingFraction: 0.66)) { milestoneShow = true }
            try? await Task.sleep(nanoseconds: 380_000_000)          // read the old number…
            // …then roll it up to the new band — the smooth numeric morph.
            withAnimation(.smooth(duration: 0.6)) { milestoneDisplay = event.bucket }
            if pulseStrength > 0 {
                try? await Task.sleep(nanoseconds: 260_000_000)      // let the roll land
                withAnimation(.easeInOut(duration: 0.5).repeatCount(pulseLegs, autoreverses: true)) {
                    pulseOn = true
                }
                try? await Task.sleep(nanoseconds: UInt64(Double(pulseLegs) * 0.5 * 1_000_000_000))
                pulseOn = false
                try? await Task.sleep(nanoseconds: 1_100_000_000)    // linger on the warning
            } else {
                try? await Task.sleep(nanoseconds: 2_400_000_000)    // hold on the new number
            }
            withAnimation(.easeIn(duration: 0.22)) { milestoneShow = false }
            withAnimation(.spring(response: 0.44, dampingFraction: 0.8)) { state.celebrating = false }
            // Settle fully into the notch before releasing the next queued crossing, so
            // two bands in one refresh read as two beats rather than one blur.
            try? await Task.sleep(nanoseconds: 700_000_000)
            store.milestoneDidFinish()
        }
    }

    // MARK: Control-Center card — follows the system light/dark appearance

    private var menuCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            // spacing 0 + the trailing pull-in below keep the two header glyphs optically
            // where they were: their 19pt hit targets add ~4pt of slack on every side, so
            // the default spacing would double the gap and hold the pin off the edge.
            HStack(spacing: 0) {
                Text("Usage")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                RefreshButton(store: store, action: onRefresh)
                Button { state.pinned.toggle() } label: {
                    Image(systemName: state.pinned ? "pin.fill" : "pin")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(state.pinned ? Color(CLAUDE_ACCENT) : Color.secondary)
                        .frame(width: 19, height: 19)
                        .contentShape(Circle())
                }
                .buttonStyle(IconButtonStyle())
                .padding(.trailing, -4)      // glyph keeps the row's 15pt inset
                .accessibilityLabel(state.pinned ? "Unpin card" : "Pin card")
                .help(state.pinned ? "Unpin" : "Pin open")
            }
            .padding(.horizontal, 15)
            .padding(.top, 13)
            .padding(.bottom, 10)

            // Drag any row to reorder the providers; the one on top drives the hover
            // lip. A DragGesture (not `.onDrag`) does the reordering — the notch panel
            // is a borderless non-activating window, so AppKit's native drag session
            // never starts, but SwiftUI gestures fire the same as the tap does.
            ForEach(Array(store.tools.enumerated()), id: \.element.id) { idx, tool in
                if idx > 0 {
                    Divider().padding(.horizontal, 15)
                }
                ToolRow(tool: tool, dragging: draggingTool?.id == tool.id)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: RowFrameKey.self,
                                               value: [tool.id: geo.frame(in: .named("reorder"))])
                    })
                    .zIndex(draggingTool?.id == tool.id ? 1 : 0)
                    .gesture(reorderGesture(tool))
            }

            HStack(spacing: 6) {
                if let ts = store.lastUpdated {
                    Text("Updated \(timeString(ts))")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                loginToggle
                Text("·")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                Button(action: onQuit) {
                    Text("Quit")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 15)
            .padding(.top, 9)
            .padding(.bottom, 12)
            .onAppear { loginEnabled = LoginItem.enabled }
        }
        .frame(width: IslandSize.expandedW)
        // Rows report their frames here so the drag can tell which slot the pointer is over.
        .coordinateSpace(name: "reorder")
        .onPreferenceChange(RowFrameKey.self) { rowFrames = $0 }
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: IslandSize.cornerExpanded, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandSize.cornerExpanded, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: IslandSize.cornerExpanded, style: .continuous))
        // No forced colorScheme — the card inherits the system appearance so it
        // matches whatever light/dark theme the Mac is currently using.
        //
        // `compositingGroup()` before `shadow` is load-bearing. `.thickMaterial` resolves
        // to an NSVisualEffectView, and SwiftUI can't rasterise that view's alpha — so a
        // bare `.shadow` gives up on the silhouette and shadows the layer's BOUNDING BOX.
        // The card stayed correctly rounded while its shadow was a hard-cornered rectangle
        // poking out past it: invisible over a dark backdrop, an obvious grey square over
        // anything light. Grouping first hands the shadow a real rounded mask to trace.
        .compositingGroup()
        // Radius stays inside RootView's 20pt horizontal / 22pt bottom padding, because
        // that padding is the only room the window gives the shadow — anything wider is
        // sliced off flat at the window edge while still visibly dark, which reads as a
        // faint square outline. An 11pt radius offset 4pt down decays to nothing within
        // ~17pt on the sides and ~21pt below, so it lands inside the budget on every side.
        .shadow(color: .black.opacity(0.30), radius: 11, y: 4)
    }

    // Live row reorder. While a row is dragged we swap it into whichever slot the
    // pointer is over (the array move animates the hop); nothing touches the network,
    // and the new order is persisted only when the drag ends.
    private func reorderGesture(_ tool: Tool) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("reorder"))
            .onChanged { value in
                if draggingTool == nil { draggingTool = tool }
                guard let drag = draggingTool else { return }
                let y = value.location.y
                // The row the pointer currently sits over (skip the one being dragged).
                guard let target = store.tools.first(where: { t in
                        guard t.id != drag.id, let f = rowFrames[t.id] else { return false }
                        return y >= f.minY && y <= f.maxY
                      }),
                      let from = store.tools.firstIndex(where: { $0.id == drag.id }),
                      let to = store.tools.firstIndex(where: { $0.id == target.id })
                else { return }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
                    store.tools.move(fromOffsets: IndexSet(integer: from),
                                     toOffset: to > from ? to + 1 : to)
                }
            }
            .onEnded { _ in
                if draggingTool != nil { store.persistOrder() }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { draggingTool = nil }
            }
    }

    // Footer control: one click registers/unregisters the login item. Only flips the
    // label once the OS confirms the new state (setEnabled returns the actual status).
    private var loginToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                loginEnabled = LoginItem.setEnabled(!loginEnabled)
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: loginEnabled ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 9, weight: .semibold))
                Text("Open at login")
                    .font(.system(size: 9.5, weight: .medium))
            }
            // Neutral, theme-aware tint — matches the adjacent Quit control rather
            // than borrowing a provider's brand colour.
            .foregroundStyle(loginEnabled ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(loginEnabled ? "Won't open automatically" : "Open automatically when you log in")
    }

    // The hover lip content: the provider the user dragged to the top, with its own
    // mark, accent and headline numbers. Providers without a percentage (pay-as-you-go)
    // fall back to their compact cost detail so the lip is never blank.
    @ViewBuilder
    private var hoverLip: some View {
        if let top = store.tools.first {
            HStack(spacing: 9) {
                logo(top.logoKey, 11, onLight: false)
                let pctMetrics = top.metrics.filter { $0.percent != nil }
                if pctMetrics.isEmpty {
                    Text(top.metrics.first?.detail.components(separatedBy: " · ").first ?? "—")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                } else {
                    HStack(spacing: 11) {
                        ForEach(pctMetrics.prefix(2)) { m in
                            lipStat(shortLabel(m.label), m.percent, accent: top.accent)
                        }
                    }
                }
            }
        }
    }

    // Compress a metric's full label to the two-or-three-character tag the lip shows.
    private func shortLabel(_ label: String) -> String {
        let l = label.lowercased()
        if l.contains("weekly") || l.contains("7d") || l.contains("week") { return "7d" }
        if l.contains("5h") || l.contains("session") { return "5h" }
        if l.contains("secondary") { return "2nd" }
        if l.contains("limit") { return "lim" }
        return String(label.prefix(3)).lowercased()
    }

    // A compact stat for the hover lip: percentage first, faint time label after ("12% 5h").
    @ViewBuilder
    private func lipStat(_ label: String, _ pct: Double?, accent: RGB) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 2.5) {
            if let p = pct {
                Text("\(Int(p.rounded()))%")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(barTint(p, accent: accent))
            } else {
                Text("—")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.3))
            }
            Text(label)
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(.white.opacity(0.3))
        }
    }

    private func timeString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }
}

// Rounded only at the bottom (top flush with the screen edge / notch).
func bottomRounded(_ r: CGFloat) -> some InsettableShape {
    UnevenRoundedRectangle(cornerRadii: .init(topLeading: 0, bottomLeading: r,
                                              bottomTrailing: r, topTrailing: 0),
                           style: .continuous)
}

// Shared logo helper. `onLight` picks the variant/tint that reads on a light card.
@ViewBuilder
func logo(_ key: String, _ size: CGFloat, onLight: Bool) -> some View {
    switch key {
    case "codex":
        // The Codex mark is white → tint it dark on a light card.
        if let img = Logos.codex {
            Image(nsImage: img)
                .renderingMode(onLight ? .template : .original)
                .resizable().interpolation(.high).scaledToFit()
                .foregroundStyle(onLight ? Color(white: 0.12) : .white)
                .frame(width: size, height: size)
        }
    case "opencode":
        // Use the dark-colored block on light, the light-colored block on dark.
        if let img = onLight ? Logos.opencodeLight : Logos.opencodeDark {
            Image(nsImage: img).resizable().interpolation(.high).scaledToFit()
                .frame(width: size, height: size)
        }
    default: // claude — full-color, reads on both
        if let img = Logos.named(key) {
            Image(nsImage: img).resizable().interpolation(.high).scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: "sparkle").font(.system(size: size * 0.8))
                .frame(width: size, height: size)
        }
    }
}

// MARK: - Tool row

struct ToolRow: View {
    let tool: Tool
    var dragging: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                // Bare provider mark — colour identity lives in the meter below.
                logo(tool.logoKey, 15, onLight: colorScheme == .light)
                Text(tool.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                if let sub = tool.subtitle {
                    Text(sub)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                // Grip affordance: fades in on hover to signal the row is draggable.
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .opacity(hovered ? 0.55 : 0)
            }

            if let err = tool.failed {
                Text(err)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(tool.metrics) { m in
                    MetricRow(metric: m, accent: tool.accent)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        // On-hover: the row grows a touch — a smooth size cue, no colour fill.
        // While dragged it lifts a little more and casts a soft shadow, so the row
        // reads as picked-up as it hops between slots.
        .scaleEffect(dragging ? 1.05 : (hovered ? 1.04 : 1.0))
        .shadow(color: .black.opacity(dragging ? 0.22 : 0), radius: 8, y: 4)
        .contentShape(Rectangle())
        .onHover { h in
            withAnimation(.spring(response: 0.32, dampingFraction: 0.7)) { hovered = h }
        }
    }
}

// The card's header icons: the glyph dips under the pointer and springs back on
// release, so a tap registers physically even when the action itself is a no-op.
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.84 : 1)
            .animation(.snappy(duration: 0.22), value: configuration.isPressed)
    }
}

// MARK: - Refresh control

// Every tap ends in a morph, and the states are honest about what happened in between:
//
//   every tap        — press dip + SF Symbols' native `.bounce`. Instant, and it doesn't
//                      claim work happened, which matters because fetches are rate-gated:
//                      `store.refresh()` usually returns before `loading` is ever set, so
//                      most clicks send nothing. The old button, driven purely off
//                      `loading`, therefore didn't move at all on those clicks.
//   request in flight — the arrow turns: winds up, holds a beat for as long as the fetch
//                      takes, then coasts to rest. Also covers fetches we didn't ask for
//                      (file activity, the 15-min backstop, a deferred retry landing).
//   tap, gate closed  — no turn, because nothing was sent. Straight to the checkmark: we
//                      fetched inside the last 30 s, so the numbers on screen are current,
//                      which is all the checkmark ever claims.
//   fetch landed     — the glyph morphs into its outcome, a checkmark or an exclamation
//                      mark, holds 1.5–2 s, then morphs back to the arrow.
//                      This is the only place a failed provider shows up at all: the card
//                      keeps displaying its last good numbers, so without this the arrow
//                      settled identically whether the fetch worked or not.
//
// The turning is hand-driven rather than `.symbolEffect(.rotate)` because that effect is
// macOS 15+ (we ship 14+) and only animates layers a symbol marks "Can Rotate" —
// arrow.clockwise has none, so it renders as a no-op. Accumulating whole 360° turns is
// what Apple's own forum thread on that lands on, and because `spin` only ever counts up
// in whole turns the glyph never rewinds and never rests askew.
//
// The morph, by contrast, is the system's: `.contentTransition(.symbolEffect(.replace))`
// is macOS 14, and unlike `.rotate` it works on any pair of symbols because it animates
// the swap rather than the glyph's internals.
struct RefreshButton: View {
    @ObservedObject var store: UsageStore
    var action: () -> Void

    // What the last fetch came back with. `nil` is the resting arrow.
    private enum Outcome {
        case ok, failed
        var glyph: String { self == .ok ? "checkmark" : "exclamationmark" }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin: Double = 0
    @State private var taps = 0                  // drives the native bounce
    @State private var hovered = false
    @State private var outcome: Outcome?
    @State private var spinTask: Task<Void, Never>?
    @State private var outcomeTask: Task<Void, Never>?

    var body: some View {
        Button {
            // Ask before tapping, because most taps send nothing: the gate holds
            // requests to one per 30 s (longer after a 429) and a swallowed refresh
            // returns without ever setting `loading`, so the falling edge below never
            // fires. Those taps still deserve the outcome morph — if we fetched inside
            // the last 30 s the numbers on screen are current, which is exactly what
            // the checkmark says. Without this the morph only ever appeared on the
            // rare tap that happened to land outside the window.
            let willFetch = store.canFetchNow
            action()
            taps += 1
            if !willFetch && !store.loading {
                showOutcome(failed: store.lastFetchFailed, afterSpin: false)
            }
        } label: {
            Image(systemName: outcome?.glyph ?? "arrow.clockwise")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(glyphStyle)
                // Morph between arrow and outcome. Sits above the rotation so a settling
                // turn carries the new glyph too, rather than snapping it in upright.
                .contentTransition(.symbolEffect(.replace.downUp))
                .symbolEffect(.bounce, options: .speed(1.4), value: taps)
                // Rotation sits inside the frame so only the glyph turns — the hover
                // disc behind it holds still.
                .rotationEffect(.degrees(spin))
                .frame(width: 19, height: 19)
                .background(Circle().fill(.primary.opacity(hovered ? 0.09 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(IconButtonStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.14)) { hovered = h } }
        .onChange(of: store.loading) { _, busy in
            if busy {
                // A fetch starting on top of a lingering outcome: drop back to the arrow
                // before winding up, so it's never the checkmark that spins.
                outcomeTask?.cancel()
                withAnimation(.snappy(duration: 0.2)) { outcome = nil }
                startTurning()
            } else {
                showOutcome(failed: store.lastFetchFailed, afterSpin: true)
            }
        }
        .accessibilityLabel(accessibilityLabel)
        .help("Refresh")
    }

    // The failure mark earns the card's own amber; the checkmark stays in the button's
    // quiet greys, because success is the expected case and doesn't need a colour.
    private var glyphStyle: AnyShapeStyle {
        if outcome == .failed { return AnyShapeStyle(Color(red: 0.96, green: 0.68, blue: 0.20)) }
        return AnyShapeStyle(hovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
    }

    private var accessibilityLabel: String {
        switch outcome {
        case .ok:     return "Usage refreshed"
        case .failed: return "Refresh failed"
        case nil:     return "Refresh usage"
        }
    }

    private func startTurning() {
        // Reduce Motion: no sustained spinning. The bounce already carried the feedback.
        guard !reduceMotion, spinTask == nil else { return }
        spinTask = Task { @MainActor in
            withAnimation(.easeIn(duration: 0.42)) { spin += 360 }        // wind up
            try? await Task.sleep(for: .milliseconds(420))
            while store.loading {                                          // hold the beat
                withAnimation(.linear(duration: 0.55)) { spin += 360 }
                try? await Task.sleep(for: .milliseconds(550))
            }
            withAnimation(.smooth(duration: 0.7)) { spin += 360 }          // coast to rest
            try? await Task.sleep(for: .milliseconds(700))
            spinTask = nil
        }
    }

    // Morph in the outcome partway through the coast-to-rest turn: by ~0.45 s `.smooth`
    // has spent most of its rotation, so the new glyph arrives as the arrow slows instead
    // of fighting it, and lands upright. Under Reduce Motion there's no turn to wait for,
    // so it swaps straight away — `.replace` is a cross-fade, which that setting allows.
    //
    // Then it holds: 1.5 s for a checkmark, 2 s for a failure, which is long enough to
    // notice and read without the button sitting on a stale answer. Only after that does
    // it morph back to the arrow, so the button always ends up offering the action again.
    private func showOutcome(failed: Bool, afterSpin: Bool) {
        outcomeTask?.cancel()
        outcomeTask = Task { @MainActor in
            // Only a fetch that actually ran leaves a turn to settle. A tap the gate
            // swallowed has no spin behind it, so the V lands immediately.
            if afterSpin && !reduceMotion { try? await Task.sleep(for: .milliseconds(450)) }
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.3)) { outcome = failed ? .failed : .ok }
            try? await Task.sleep(for: .milliseconds(failed ? 2000 : 1500))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.3)) { outcome = nil }
            outcomeTask = nil
        }
    }
}

// Each provider row publishes its frame (in the card's "reorder" space) so the drag
// gesture can tell which slot the pointer is hovering. Frames merge into one dict.
struct RowFrameKey: PreferenceKey {
    static var defaultValue: [Tool.ID: CGRect] = [:]
    static func reduce(value: inout [Tool.ID: CGRect], nextValue: () -> [Tool.ID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct MetricRow: View {
    let metric: Metric
    let accent: RGB

    var body: some View {
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 6) {
                Text(metric.label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.75))
                Spacer(minLength: 0)
                if let p = metric.percent {
                    Text("\(Int(p.rounded()))%")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                Text(metric.detail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            if let p = metric.percent {
                GeometryReader { geo in
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(barTint(p, accent: accent))
                                .frame(width: max(3, geo.size.width * CGFloat(min(p, 100) / 100)))
                        }
                }
                .frame(height: 4.5)
            }
        }
    }
}
