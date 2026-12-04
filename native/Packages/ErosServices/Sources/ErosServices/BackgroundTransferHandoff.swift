import Foundation

/// Waiters and inbox records are changed together under the delegate's lock.
/// Each action captures the waiter or route selected by that state change.
public struct BackgroundTransferHandoff {
    public typealias Waiter = @Sendable (Result<Data, any Error>) -> Void
    public typealias Delivery = () -> Void

    private struct Registration {
        let taskID: Int
        let waiter: Waiter
    }

    private var registrations: [BackgroundTransferTicket: Registration] = [:]

    public init() {}

    public func hasWaiter(for ticket: BackgroundTransferTicket) -> Bool {
        registrations[ticket] != nil
    }

    public mutating func register(_ waiter: @escaping Waiter, for ticket: BackgroundTransferTicket, taskID: Int) {
        precondition(!hasWaiter(for: ticket))
        registrations[ticket] = Registration(taskID: taskID, waiter: waiter)
    }

    public mutating func take(_ ticket: BackgroundTransferTicket, taskID: Int) -> Waiter? {
        guard registrations[ticket]?.taskID == taskID else { return nil }
        return registrations.removeValue(forKey: ticket)?.waiter
    }

    public mutating func takeAll() -> [Waiter] {
        let result = registrations.values.map(\.waiter)
        registrations.removeAll()
        return result
    }

    public mutating func receive(_ bytes: Data, ticket: BackgroundTransferTicket, taskID: Int,
                                 inbox: BackgroundDownloadInbox, records: inout [String: BackgroundDownloadInbox.Record],
                                 route: BackgroundReceiptRoute?) throws -> Delivery? {
        guard let record = records[ticket.key], record.ticket == ticket,
              record.taskID == taskID, !record.complete else { return nil }
        try inbox.receive(bytes, ticket: ticket, records: &records)
        if let waiter = take(ticket, taskID: taskID) {
            return { waiter(.success(bytes)) }
        }
        return route.map { route in
            { Task { try? await route.deliver(ticket, bytes: bytes) } }
        }
    }

    public static func perform(after lock: NSLock, preparing update: () -> Delivery?) {
        let delivery = lock.withLock(update)
        delivery?()
    }
}
