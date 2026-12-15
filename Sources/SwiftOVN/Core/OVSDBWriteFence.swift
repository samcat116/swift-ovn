#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// Guard operations that every write transaction to one database must carry
/// while a task runs inside `run(_:)`.
///
/// This is the client half of fencing a writer out at the storage boundary.
/// A check made before a transaction is sent (a fresh read, a lease lookup)
/// leaves a window: the writer can be replaced after the check and still
/// commit. Operations appended to the transaction itself close it, because an
/// OVSDB transaction is all-or-nothing (RFC 7047 §4.1.3): when a guard `wait`
/// fails, none of the transaction's writes are committed.
///
/// The fence is a task-local value, so it covers exactly the work done inside
/// `run(_:)` (child tasks included) and nothing a different task sends on the
/// same connection. A caller can fence one kind of write, such as shared
/// topology, without also fencing writes it owns under a different model.
///
/// Only transactions that write (`insert`, `update`, `mutate` or `delete`)
/// against `database` get the guard. Reads go through unchanged, so a fenced
/// writer can still observe the database. The guard operations are appended
/// after the caller's own, so the result indices the caller reads are
/// unchanged, and their results are removed before the reply is returned.
/// When a guard operation is what failed, the transaction throws
/// `OVNManagerError.writeFenced`.
public struct OVSDBWriteFence: Sendable, Equatable {
    /// The database whose write transactions are guarded.
    public let database: String
    /// The guard operations, normally `wait` operations with `timeout: 0`.
    public let operations: [OVSDBOperation]

    public init(database: String, operations: [OVSDBOperation]) {
        self.database = database
        self.operations = operations
    }

    /// The fence in force for the current task, if any.
    @TaskLocal public static var current: OVSDBWriteFence?

    /// Runs `body` with this fence applied to its write transactions.
    public func run<R>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> R
    ) async rethrows -> R {
        try await Self.$current.withValue(self, operation: body)
    }

    /// The operation types that change the database.
    static let writeOperations: Set<OVSDBOperationType> = [.insert, .update, .mutate, .delete]

    /// The guard operations to append to `operations` bound for `database`,
    /// or an empty array when the fence does not apply.
    func guardOperations(for operations: [OVSDBOperation], in database: String) -> [OVSDBOperation] {
        guard database == self.database,
            operations.contains(where: { Self.writeOperations.contains($0.op) })
        else { return [] }
        return self.operations
    }
}

// MARK: - Writer epochs

/// The writer epoch stored in a database's `NB_Global.external_ids`, and the
/// outcome of claiming one (see `OVNManager.claimWriterEpoch(_:key:)`).
///
/// An epoch is a fencing token: whoever hands out writer roles gives each new
/// writer a larger number, and the database remembers the largest one that has
/// claimed it. A fence built with `OVNManager.writerEpochFence(_:key:)` makes
/// every write from an older writer fail atomically once a newer one has
/// claimed the database.
public enum OVNWriterEpochClaim: Sendable, Equatable {
    /// This call stored the epoch. `previous` is what was stored before, nil
    /// when the database had none.
    case claimed(previous: UInt64?)
    /// The database already held exactly this epoch.
    case alreadyHeld
    /// A newer writer holds the database. Nothing was written.
    case superseded(by: UInt64)
}
