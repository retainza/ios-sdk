import Foundation

/// Client-side bookkeeping for in-app delivery. Pure: no network, no UI.
///
/// The server's `GET /inapp/pending` is the source of truth for what is still
/// waiting, and ANY ack takes a message out of it. So:
///
/// - `shown` is acked when a message is actually on screen, never when it is
///   merely fetched. What is not displayed yet stays pending server-side and
///   survives the app being closed.
/// - One message on screen at a time; the rest wait, oldest first (in the order
///   this client first saw them: the server gives no order).
/// - A message is never offered twice while it is on screen, while an ack for
///   it is in flight, or after an ack for it failed. A failed ack is re-sent on
///   a later poll while the server still lists the message.
/// - A dismissal or click before the `shown` ack lands never brings it back.
/// - A different user means a clean slate.
///
/// A value type owned by the `RetainzaClient` actor, so it needs no locking.
/// The same unit exists in the JS (`inapp-queue.ts`), Android and Flutter SDKs.
struct InAppQueue {
    private enum AckState { case inFlight, ok, failed }

    private struct AckRecord {
        var shown: AckState?
        var terminal: (action: InAppAction, state: AckState)?
    }

    private(set) var owner: String?
    private(set) var current: InAppMessage?
    private var listed: [InAppMessage] = []
    private var firstSeen: [String: Int] = [:]
    private var seq = 0
    private var acks: [String: AckRecord] = [:]
    private var offered: Set<String> = []
    private var fetchTicket = 0
    private var appliedTicket = 0

    /// Call before each fetch; pass the ticket to `sync`.
    mutating func beginFetch() -> Int {
        fetchTicket += 1
        return fetchTicket
    }

    /// Apply a successful fetch made for `owner`.
    ///
    /// `applied` is false for a response older than one already applied: it may
    /// still list a message whose ack landed in between. `withdrawn` is the
    /// message that must come off screen because the owner changed.
    mutating func sync(owner newOwner: String, messages: [InAppMessage], ticket: Int)
        -> (applied: Bool, withdrawn: InAppMessage?)
    {
        guard ticket >= appliedTicket else { return (false, nil) }
        appliedTicket = ticket
        var withdrawn: InAppMessage?
        if let owner, owner != newOwner {
            withdrawn = current
            clearState()
        }
        owner = newOwner

        var seen: Set<String> = []
        var unique: [InAppMessage] = []
        for message in messages where !message.msgId.isEmpty && !seen.contains(message.msgId) {
            seen.insert(message.msgId)
            unique.append(message)
            if firstSeen[message.msgId] == nil {
                firstSeen[message.msgId] = seq
                seq += 1
            }
        }
        listed = unique

        // The server no longer lists it: whatever we knew about it is settled.
        let onScreen = current?.msgId
        let keep: (String) -> Bool = { seen.contains($0) || $0 == onScreen }
        firstSeen = firstSeen.filter { keep($0.key) }
        acks = acks.filter { keep($0.key) }
        offered = offered.filter(keep)
        return (true, withdrawn)
    }

    /// On screen, handed over, or acked: must not be offered again.
    func isHandled(_ msgId: String) -> Bool {
        current?.msgId == msgId || acks[msgId] != nil || offered.contains(msgId)
    }

    /// The oldest listed message not yet handled that `accept` takes. Nil while
    /// one is on screen.
    func next(where accept: (InAppMessage) -> Bool = { _ in true }) -> InAppMessage? {
        guard current == nil else { return nil }
        return listed
            .sorted { (firstSeen[$0.msgId] ?? 0) < (firstSeen[$1.msgId] ?? 0) }
            .first { !isHandled($0.msgId) && accept($0) }
    }

    /// It is going on screen.
    mutating func begin(_ message: InAppMessage) {
        current = message
    }

    /// A self-handled message was handed to the app's own renderer.
    mutating func offer(_ msgId: String) {
        offered.insert(msgId)
    }

    /// Take the on-screen message off without an ack (unmount, logout).
    @discardableResult
    mutating func release() -> InAppMessage? {
        defer { current = nil }
        return current
    }

    /// About to send `action`. False when it must NOT be sent: the same action
    /// is in flight or done, or (for `shown`) the message was already clicked or
    /// dismissed. A clicked/dismissed ack takes the message off the screen.
    mutating func willAck(_ msgId: String, _ action: InAppAction) -> Bool {
        var record = acks[msgId] ?? AckRecord()
        if action == .shown {
            if record.terminal != nil || record.shown == .inFlight || record.shown == .ok { return false }
            record.shown = .inFlight
        } else {
            if current?.msgId == msgId { current = nil }
            // The same action twice is a double ack. A different one (a dismiss
            // after a click) is the app's call; the server keeps the stronger.
            if let terminal = record.terminal, terminal.action == action, terminal.state != .failed { return false }
            record.terminal = (action, .inFlight)
        }
        acks[msgId] = record
        return true
    }

    /// Record an ack the app sent directly; never suppressed.
    mutating func noteAck(_ msgId: String, _ action: InAppAction) {
        var record = acks[msgId] ?? AckRecord()
        if action == .shown {
            record.shown = .inFlight
        } else {
            record.terminal = (action, .inFlight)
            if current?.msgId == msgId { current = nil }
        }
        acks[msgId] = record
    }

    /// The outcome of an ack.
    mutating func acked(_ msgId: String, _ action: InAppAction, ok: Bool) {
        guard var record = acks[msgId] else { return }
        let state: AckState = ok ? .ok : .failed
        if action == .shown {
            if record.shown == .inFlight { record.shown = state }
        } else if let terminal = record.terminal, terminal.action == action, terminal.state == .inFlight {
            record.terminal = (action, state)
        }
        acks[msgId] = record
    }

    /// Failed acks for messages the server still lists, to send again. Each is
    /// marked in flight.
    mutating func retries() -> [(msgId: String, action: InAppAction)] {
        var out: [(msgId: String, action: InAppAction)] = []
        for message in listed {
            guard var record = acks[message.msgId] else { continue }
            if record.shown == .inFlight || record.terminal?.state == .inFlight { continue }
            if let terminal = record.terminal, terminal.state == .failed {
                record.terminal = (terminal.action, .inFlight)
                out.append((message.msgId, terminal.action))
            } else if record.terminal == nil, record.shown == .failed {
                record.shown = .inFlight
                out.append((message.msgId, .shown))
            }
            acks[message.msgId] = record
        }
        return out
    }

    /// Forget everything (logout). Returns the message that must come off screen.
    @discardableResult
    mutating func reset() -> InAppMessage? {
        let onScreen = current
        clearState()
        owner = nil
        // In-flight fetches were made for the previous user; drop their results.
        appliedTicket = fetchTicket + 1
        return onScreen
    }

    private mutating func clearState() {
        listed = []
        firstSeen = [:]
        acks = [:]
        offered = []
        current = nil
    }
}
