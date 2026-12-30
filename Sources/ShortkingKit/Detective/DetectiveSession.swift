import AppKit
import Combine
import Foundation

/// The investigation of a single combination — "I pressed ⌘⇧G and the wrong thing
/// happened. Who ate it?"
///
/// Three independent techniques feed one verdict panel, ordered by how decisive
/// they are:
///
/// 1. **Live capture** — the per-pid `systemDefined` sniffer names the receiving
///    process outright, plus the sandwich taps classify *how* the key was consumed.
/// 2. **Blackout** — separates "a WindowServer hotkey ate it" from everything else
///    in one press.
/// 3. **Identify by restart** — differential binary search, when nothing live works.
///
/// Side-channel correlation runs underneath all of them, because it is the only
/// thing that sees event-tap claimants at all.
@MainActor
public final class DetectiveSession: ObservableObject {

    public struct Finding: Identifiable, Sendable {
        public enum Kind: String, Sendable {
            case named
            case classification
            case sideChannel
            case blackout
            case inventory
            case note

            public var displayName: String {
                switch self {
                case .named:          return "Owner identified"
                case .classification: return "How it was consumed"
                case .sideChannel:    return "Side-channel signal"
                case .blackout:       return "Blackout result"
                case .inventory:      return "From the inventory"
                case .note:           return "Note"
                }
            }
        }

        public var id = UUID()
        public var kind: Kind
        public var headline: String
        public var detail: String
        public var confidence: Double
        public var at: Date = Date()
    }

    // MARK: - State

    @Published public private(set) var combo: KeyCombo?
    @Published public private(set) var findings: [Finding] = []
    @Published public private(set) var isCapturing = false
    @Published public private(set) var capturedProcessCount = 0
    @Published public private(set) var blackoutActive = false
    @Published public private(set) var blackoutRemaining = 0
    @Published public private(set) var lastError: String?

    private let sniffer = SystemDefinedSniffer()
    private let sandwich = SandwichTaps()
    private let sideChannel: SideChannelCorrelator
    public let blackout = BlackoutController()

    private let store: AttributionStore
    private var captureTimeout: Task<Void, Never>?
    private var blackoutTicker: Timer?
    private var suspectPIDs: Set<Int32> = []
    private var reactionWatch: Task<Void, Never>?
    private var captureID: UUID?
    private var captureCorrelation = LiveCaptureCorrelation()

    /// How long a live capture stays armed before tearing itself down.
    public var captureDuration: TimeInterval = 30

    public convenience init(store: AttributionStore) {
        self.init(store: store, sideChannel: SideChannelCorrelator())
    }

    init(store: AttributionStore, sideChannel: SideChannelCorrelator) {
        self.store = store
        self.sideChannel = sideChannel
        // `onEnd` fires from `BlackoutController.restore()`, which is already on the
        // main actor — the assumption is checked, not waved through.
        blackout.onEnd = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.blackoutActive = false
                self.blackoutRemaining = 0
                self.blackoutTicker?.invalidate()
                self.blackoutTicker = nil
            }
        }
    }

    deinit {
        sniffer.stop()
        sandwich.stop()
    }

    // MARK: - Setup

    /// Points the session at a combination and seeds it with what the inventory
    /// already knows, so the user starts from evidence rather than a blank screen.
    public func investigate(combo: KeyCombo, knownClaims: [Claim], probeReport: ProbeReport?) {
        reset()
        self.combo = combo

        for claim in knownClaims where claim.combo == combo {
            findings.append(
                Finding(
                    kind: .inventory,
                    headline: "\(claim.ownerName) — \(claim.label ?? "no label")",
                    detail: "\(claim.layer.displayName) layer, \(claim.status.displayName). "
                        + (claim.enabled ? "" : "Disabled. ")
                        + (claim.evidence.first?.summary ?? ""),
                    confidence: claim.confidence
                )
            )
        }

        if let outcome = probeReport?.outcome(for: combo) {
            switch outcome {
            case .claimed:
                findings.append(
                    Finding(
                        kind: .inventory,
                        headline: "The global hotkey probe found a registration conflict",
                        detail: "WindowServer refused the probe’s exclusive Carbon registration "
                            + "because the shortcut was already registered. The refusal does not identify its owner.",
                        confidence: 0.5
                    )
                )
            case .restricted:
                findings.append(
                    Finding(
                        kind: .note,
                        headline: "macOS refused the probe’s hotkey registration",
                        detail: "The probe tried to register this shortcut as a Carbon global hotkey. "
                            + "App menus and event taps can still handle the key.",
                        confidence: 1.0
                    )
                )
            case .accepted:
                findings.append(
                    Finding(
                        kind: .note,
                        headline: "Probe registration succeeded",
                        detail: "Another app can still hold a shared registration for this shortcut.",
                        confidence: 0.5
                    )
                )
            case .free:
                findings.append(
                    Finding(
                        kind: .inventory,
                        headline: "The probe found no conflicting Carbon registration",
                        detail: "The probe registered this shortcut successfully. Event taps, remaps "
                            + "and app-menu commands can still handle it.",
                        confidence: 0.5
                    )
                )
            case .unknown:
                break
            }
        }
    }

    public func reset() {
        stopCapture()
        combo = nil
        findings = []
        lastError = nil
    }

    // MARK: - Live capture

    /// Arms the sniffer and the sandwich taps, then waits for the user to press.
    public func startCapture(
        eventTaps: [EventTapInfo],
        capabilityClaims: [Claim],
        runningApps: [RunningApp]
    ) {
        guard !isCapturing else { return }
        lastError = nil
        let suspects = SystemDefinedSniffer.suspects(
            eventTaps: eventTaps,
            capabilityClaims: capabilityClaims,
            runningApps: runningApps
        )
        let captureID = beginCapture(suspectPIDs: Set(suspects.map(\.pid)))

        // Both callbacks are delivered on the main queue by their sources.
        let attached = sniffer.start(apps: suspects) { [weak self] delivery in
            MainActor.assumeIsolated {
                self?.record(delivery: delivery, captureID: captureID)
            }
        }

        let sandwichStarted = sandwich.start(
            onPress: { [weak self] combo, at in
                MainActor.assumeIsolated {
                    self?.recordPress(combo, at: at, captureID: captureID)
                }
            },
            onObservation: { [weak self] observation in
                MainActor.assumeIsolated {
                    guard let self, self.captureID == captureID else { return }
                    self.record(observation: observation)
                }
            }
        )

        guard !attached.isEmpty || sandwichStarted else {
            stopCapture()
            lastError = "Could not install any event taps. Grant Input Monitoring in "
                + "System Settings ▸ Privacy & Security, then try again."
            return
        }

        capturedProcessCount = attached.count
        isCapturing = true

        captureTimeout?.cancel()
        captureTimeout = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.captureDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.stopCapture()
        }

        findings.append(
            Finding(
                kind: .note,
                headline: "Listening on " + Plural.count(attached.count, "process"),
                detail: "Press \(combo?.displayString ?? "the shortcut") now. Capture stops "
                    + "automatically after \(Int(captureDuration)) seconds.",
                confidence: 1.0
            )
        )
    }

    public func stopCapture() {
        captureID = nil
        captureCorrelation.reset()
        captureTimeout?.cancel()
        captureTimeout = nil
        reactionWatch?.cancel()
        reactionWatch = nil
        sniffer.stop()
        sandwich.stop()
        isCapturing = false
        capturedProcessCount = 0
    }

    func beginCapture(suspectPIDs: Set<Int32> = []) -> UUID {
        let id = UUID()
        captureID = id
        self.suspectPIDs = suspectPIDs
        captureCorrelation.reset(target: combo)
        return id
    }

    func recordPress(_ combo: KeyCombo, at: Date, captureID: UUID) {
        guard self.captureID == captureID else { return }
        captureCorrelation.recordPress(combo, at: at)
        if combo == self.combo { watchForReactions(to: combo) }
    }

    func record(delivery: SystemDefinedSniffer.Delivery, captureID: UUID) {
        guard self.captureID == captureID, delivery.isKeyDown,
              captureCorrelation.takeMatchingDelivery(at: delivery.receivedAt) else { return }
        guard let combo else { return }

        findings.insert(
            Finding(
                kind: .named,
                headline: "\(delivery.ownerName) received the hotkey",
                detail: "WindowServer delivered a system-defined event (subtype 6) to "
                    + "\(delivery.ownerName) (pid \(delivery.pid)) with hotkey identifier "
                    + String(format: "0x%llX", UInt64(bitPattern: Int64(delivery.hotKeyID)))
                    + ". That identifier is the registration's address inside that process, so "
                    + "repeated presses of the same shortcut will show the same value.",
                confidence: 0.95
            ),
            at: 0
        )

        // A live capture is near-proof, and weighted accordingly in the ledger.
        store.record([
            AttributionObservation(
                comboKey: combo.groupingKey,
                ownerIdentity: delivery.bundleID ?? delivery.ownerName,
                ownerName: delivery.ownerName,
                kind: .liveCapture
            )
        ])
    }

    private func record(observation: SandwichTaps.Observation) {
        guard let combo, observation.combo == combo else { return }

        findings.append(
            Finding(
                kind: .classification,
                headline: observation.verdict.displayName,
                detail: observation.explanation,
                confidence: 0.8
            )
        )
    }

    /// Looks at what changes in the moments after a press.
    ///
    /// The comparison starts at the press. Starting with the capture would count
    /// everything that ran while the user was getting ready.
    private func watchForReactions(to combo: KeyCombo) {
        // A held key repeats faster than the window ends.
        guard reactionWatch == nil else { return }
        let before = sideChannel.snapshot()
        reactionWatch = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(SideChannelCorrelator.window * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.reactionWatch = nil
            self.recordReactions(to: combo, since: before)
        }
    }

    private func recordReactions(to combo: KeyCombo, since before: SideChannelCorrelator.Snapshot) {
        let signals = sideChannel.correlate(
            before: before, after: sideChannel.snapshot(), suspectPIDs: suspectPIDs
        )

        for signal in signals.prefix(3) {
            findings.append(
                Finding(
                    kind: .sideChannel,
                    headline: "\(signal.owner.name) — \(signal.kind.displayName)",
                    detail: signal.detail
                        + (signal.isKnownSuspect
                            ? " This process also has an event tap installed, which makes it a "
                                + "strong candidate even though it registers nothing we can read."
                            : ""),
                    confidence: signal.isKnownSuspect ? 0.4 : 0.2
                )
            )
        }

        store.record(SideChannelCorrelator.observations(from: signals, combo: combo))
    }

    // MARK: - Blackout

    public func startBlackout(duration: TimeInterval = 10) {
        do {
            try blackout.begin(duration: duration)
            blackoutActive = true
            blackoutRemaining = blackout.remainingSeconds
            blackoutTicker?.invalidate()
            blackoutTicker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.blackoutRemaining = self.blackout.remainingSeconds
                }
            }
            if let blackoutTicker { RunLoop.main.add(blackoutTicker, forMode: .common) }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func endBlackout() {
        blackout.restore()
    }

    /// Records what the user reported after the blackout test.
    public func reportBlackoutResult(shortcutWorked: Bool) {
        guard let combo else { return }
        findings.append(
            Finding(
                kind: .blackout,
                headline: shortcutWorked
                    ? "A WindowServer hotkey was consuming it"
                    : "No WindowServer hotkey is responsible",
                detail: BlackoutController.interpret(
                    shortcutWorkedDuringBlackout: shortcutWorked,
                    combo: combo
                ),
                confidence: 0.85
            )
        )
    }

    // MARK: - Verdict

    /// The single best answer so far, or `nil` when nothing conclusive has landed.
    public var verdict: Finding? {
        findings
            .filter { $0.kind == .named || $0.kind == .inventory }
            .max { $0.confidence < $1.confidence }
    }
}
