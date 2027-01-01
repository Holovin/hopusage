import Foundation
import Observation

/// Fork: remembers that a card's limits were reset on the server before their scheduled time, so the
/// card's header can say "Reset was 14:20" until the user has seen it.
///
/// A notice goes away only when both are true: the user has had it on screen, and a limit that was
/// reset is in use again. Background refreshes alone never remove it. Everything is persisted, so a
/// notice (and a reset that happens while the app isn't running) survives a relaunch.
///
/// Independent of the Server Resets alert and its toggle; both use the same drop rule
/// (`PaceNotificationLogic.unexpectedReset`).
@MainActor
@Observable
final class ResetNoticeStore {
    struct Notice: Codable, Equatable {
        /// When the limits were reset, as closely as the readings tell.
        var at: Date
        /// Labels of the limits that were reset.
        var limits: Set<String>
        var seen = false
    }

    /// The last reading of one card's limits — the baseline the next reading is compared with.
    private struct Reading: Codable {
        struct Limit: Codable {
            var usedFraction: Double
            var resetsAt: Date?
        }
        var at: Date
        var account: String?
        var limits: [String: Limit]
    }

    private struct Card: Codable {
        var reading: Reading
        var notice: Notice?
    }

    private static let storageKey = "resetNotices"
    /// Below this a percent limit still reads 0%.
    private static let inUseFraction = 0.005

    @ObservationIgnored private let defaults: UserDefaults
    private var cards: [String: Card]
    @ObservationIgnored private var hasPendingSave = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.storageKey) else {
            cards = [:]
            return
        }
        do {
            cards = try JSONDecoder().decode([String: Card].self, from: data)
        } catch {
            AppLog.error(.config, "reset notices unreadable, starting over: \(error.localizedDescription)")
            cards = [:]
        }
    }

    func notice(for providerID: String) -> Notice? {
        cards[providerID]?.notice
    }

    /// Compares a fresh snapshot with the previous one. `account` is the login that produced it: another
    /// account starts over instead of looking like a reset. `shownLimits` are the limits turned on for the
    /// card: a reset of one the user doesn't see would leave a notice they can't explain or clear.
    func observe(
        _ snapshot: ProviderSnapshot, providerID: String, account: String?, shownLimits: Set<String>,
        deferPersistence: Bool = false
    ) {
        let now = snapshot.refreshedAt
        var limits: [String: Reading.Limit] = [:]
        var periods: [String: TimeInterval] = [:]
        for case .progress(let label, let used, let limit, let format, let resetsAt, let periodMs, _, _) in snapshot.lines
        where format.metricKind == .percent && limit > 0 {
            limits[label] = .init(usedFraction: used / limit, resetsAt: resetsAt)
            periods[label] = periodMs.map { TimeInterval($0) / 1000 }
        }
        guard !limits.isEmpty else { return }

        guard let card = cards[providerID], card.reading.account == account else {
            cards[providerID] = Card(reading: Reading(at: now, account: account, limits: limits))
            changed(deferPersistence: deferPersistence)
            return
        }
        let previous = card.reading
        guard now > previous.at else { return }

        let reset = limits.filter { label, limit in
            shownLimits.contains(label) && PaceNotificationLogic.unexpectedReset(
                usedFraction: limit.usedFraction,
                resetsAt: limit.resetsAt,
                previousUsedFraction: previous.limits[label]?.usedFraction,
                previousReset: previous.limits[label]?.resetsAt,
                now: now
            ) == .usageDropped
        }
        // A limit missing from this reading, or its reset time, keeps the last known value.
        var merged = previous.limits
        for (label, limit) in limits {
            merged[label] = .init(
                usedFraction: limit.usedFraction,
                resetsAt: limit.resetsAt ?? previous.limits[label]?.resetsAt
            )
        }
        var next = Card(reading: Reading(at: now, account: account, limits: merged), notice: card.notice)
        if !reset.isEmpty {
            // A window that started between the two readings started at the reset. That is closer than
            // the time of this reading when the Mac slept in between.
            let starts = reset.compactMap { label, limit -> Date? in
                guard let resetsAt = limit.resetsAt, let period = periods[label] else { return nil }
                let start = resetsAt.addingTimeInterval(-period)
                return start > previous.at && start <= now ? start : nil
            }
            next.notice = Notice(at: starts.min() ?? now, limits: Set(reset.keys))
            AppLog.info(.notifications, "\(providerID) limits reset early: \(reset.keys.sorted().joined(separator: ", "))")
        }
        cards[providerID] = Self.droppingFinishedNotice(next)
        changed(deferPersistence: deferPersistence)
    }

    /// The notice was on screen and no longer is. Marking it only then keeps it from vanishing while the
    /// user is looking at it for the first time.
    func markSeen(_ notice: Notice, for providerID: String) {
        guard var card = cards[providerID], card.notice == notice, !notice.seen else { return }
        card.notice?.seen = true
        cards[providerID] = Self.droppingFinishedNotice(card)
        changed(deferPersistence: false)
    }

    private static func droppingFinishedNotice(_ card: Card) -> Card {
        guard let notice = card.notice, notice.seen else { return card }
        let inUse = notice.limits.contains { (card.reading.limits[$0]?.usedFraction ?? 0) >= inUseFraction }
        guard inUse else { return card }
        var card = card
        card.notice = nil
        return card
    }

    private func changed(deferPersistence: Bool) {
        hasPendingSave = true
        if !deferPersistence { persistPending() }
    }

    func persistPending() {
        guard hasPendingSave else { return }
        do {
            defaults.set(try JSONEncoder().encode(cards), forKey: Self.storageKey)
            hasPendingSave = false
        } catch {
            AppLog.error(.config, "reset notices not saved: \(error.localizedDescription)")
        }
    }
}
