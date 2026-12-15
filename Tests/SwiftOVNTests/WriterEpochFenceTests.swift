import Foundation
import Testing
import NIO
import NIOPosix
@testable import SwiftOVN

/// The write fence and writer-epoch claim. A fence is only worth anything if
/// its guard rides inside the same transaction as the writes it protects, so
/// most of these tests assert on what reached the server rather than on a
/// return value.
@Suite("Writer epoch fence")
final class WriterEpochFenceTests {

    private let group: MultiThreadedEventLoopGroup
    private let key = "test:writer-epoch"
    private let globalUUID = "6f0c1a5e-3b0d-4a49-9f61-0d2a9c3e1b77"

    init() {
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    deinit {
        // Never `syncShutdownGracefully()` here; see `MessageRoutingTests.deinit`.
        group.shutdownGracefully { _ in }
    }

    private func connectedManager(
        answering results: [[Any]]
    ) async throws -> (OVNManager, EventLoopFuture<[[UInt8]]>) {
        let recorded = group.next().makePromise(of: [[UInt8]].self)
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(
                    OVSDBScriptedTransactHandler(results: results, transactions: recorded)
                )
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let port = try #require(server.localAddress?.port)
        let manager = OVNManager(
            endpoint: .tcp(host: "127.0.0.1", port: port),
            database: OVNDatabase.northbound,
            eventLoopGroup: group
        )
        try await manager.connect()
        return (manager, recorded.futureResult)
    }

    private func operations(of request: [UInt8]) throws -> [[String: Any]] {
        let json = try #require(JSONSerialization.jsonObject(with: Data(request)) as? [String: Any])
        let params = try #require(json["params"] as? [Any])
        #expect(params.first as? String == OVNDatabase.northbound)
        return params.dropFirst().compactMap { $0 as? [String: Any] }
    }

    /// A `select` reply carrying one `NB_Global` row with `externalIDs`.
    private func globalRow(_ externalIDs: [String: String]) -> [Any] {
        let pairs: [[String]] = externalIDs.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }
        return [["rows": [["_uuid": ["uuid", globalUUID], "external_ids": ["map", pairs]]]]]
    }

    /// Whether `operation` is the fence's guard for `epoch`.
    private func isGuard(_ operation: [String: Any], epoch: String) -> Bool {
        guard operation["op"] as? String == "wait",
            operation["table"] as? String == "NB_Global",
            operation["until"] as? String == "!=",
            operation["timeout"] as? Int == 0,
            let clause = operation["where"] as? [[Any]], clause.count == 1,
            clause[0][0] as? String == "external_ids",
            clause[0][1] as? String == "includes",
            let map = clause[0][2] as? [Any], map.first as? String == "map",
            let pairs = map.last as? [[String]]
        else { return false }
        return pairs == [[key, epoch]]
    }

    // MARK: Guard placement

    @Test("A write inside the fence carries the guard after its own operations")
    func writeInsideFenceCarriesGuard() async throws {
        let (manager, recorded) = try await connectedManager(answering: [[["count": 1], [String: Any]()]])
        let fence = manager.writerEpochFence(7, key: key)

        try await fence.run {
            try await manager.updateNBGlobalOptions(["k": "v"])
        }
        try await manager.disconnect()

        let transactions = try await recorded.get()
        let operations = try self.operations(of: try #require(transactions.first))
        #expect(operations.count == 2)
        #expect(operations.first?["op"] as? String == "mutate")
        #expect(isGuard(try #require(operations.last), epoch: "7"))
    }

    @Test("Reads inside the fence and writes outside it go out unchanged")
    func readsAndUnfencedWritesCarryNoGuard() async throws {
        let (manager, recorded) = try await connectedManager(answering: [
            globalRow([key: "7"]),
            [["count": 1]],
        ])
        let fence = manager.writerEpochFence(7, key: key)
        let key = self.key

        let stored = try await fence.run { try await manager.writerEpoch(key: key) }
        try await manager.updateNBGlobalOptions(["k": "v"])
        try await manager.disconnect()

        #expect(stored == 7)

        let transactions = try await recorded.get()
        #expect(transactions.count == 2)
        for transaction in transactions {
            #expect(try operations(of: transaction).allSatisfy { !isGuard($0, epoch: "7") })
        }
    }

    @Test("A fence for another database does not apply")
    func fenceForAnotherDatabaseDoesNotApply() {
        let fence = OVNManager.writerEpochFence(1, key: key, database: OVNDatabase.southbound)
        let write = OVSDBOperation.delete(from: "Logical_Router", where: [])
        #expect(fence.guardOperations(for: [write], in: OVNDatabase.northbound).isEmpty)
        #expect(fence.guardOperations(for: [write], in: OVNDatabase.southbound).count == 1)
        #expect(fence.guardOperations(for: [.select(from: "Logical_Router")], in: OVNDatabase.southbound).isEmpty)
    }

    // MARK: Guard results

    @Test("A failed guard throws writeFenced")
    func failedGuardThrowsWriteFenced() async throws {
        let (manager, _) = try await connectedManager(answering: [
            [["count": 1], ["error": "timed out", "details": "\"where\" clause test failed"]]
        ])
        let fence = manager.writerEpochFence(7, key: key)

        var caught: OVNManagerError?
        do {
            try await fence.run { try await manager.updateNBGlobalOptions(["k": "v"]) }
        } catch {
            caught = error as? OVNManagerError
        }
        try await manager.disconnect()
        #expect(caught?.errorCase == .writeFenced)
    }

    @Test("Guard results are removed and a commit error past them is kept in place")
    func guardResultsAreRemoved() throws {
        let commitError: JSONValue = .object(["error": .string("referential integrity violation")])
        let stripped = try JSONRPCClient.removingFenceResults(
            [.object(["count": .number(1)]), .object([:]), commitError],
            operationCount: 1, guardCount: 1)
        #expect(stripped == [.object(["count": .number(1)]), commitError])
    }

    @Test("An earlier failure leaves the guard unevaluated and is reported as itself")
    func earlierFailureIsNotFenced() throws {
        let failure: JSONValue = .object(["error": .string("constraint violation")])
        let stripped = try JSONRPCClient.removingFenceResults([failure], operationCount: 1, guardCount: 1)
        #expect(stripped == [failure])
    }

    // MARK: Claim

    @Test("Claiming the epoch already stored writes nothing")
    func claimingHeldEpochWritesNothing() async throws {
        let (manager, recorded) = try await connectedManager(answering: [globalRow([key: "7"])])
        let claim = try await manager.claimWriterEpoch(7, key: key)
        try await manager.disconnect()

        #expect(claim == .alreadyHeld)
        #expect(try await recorded.get().count == 1)
    }

    @Test("A newer stored epoch is never lowered")
    func newerEpochIsNotLowered() async throws {
        let (manager, recorded) = try await connectedManager(answering: [globalRow([key: "9", "other": "x"])])
        let claim = try await manager.claimWriterEpoch(7, key: key)
        try await manager.disconnect()

        #expect(claim == .superseded(by: 9))
        #expect(try await recorded.get().count == 1, "A superseded claim must not write")
    }

    @Test("An older epoch is replaced by a compare-and-swap on the whole map")
    func olderEpochIsSwapped() async throws {
        let (manager, recorded) = try await connectedManager(answering: [
            globalRow([key: "3", "other": "x"]),
            [[String: Any](), ["count": 1]],
        ])
        let claim = try await manager.claimWriterEpoch(7, key: key)
        try await manager.disconnect()

        #expect(claim == .claimed(previous: 3))
        let transactions = try await recorded.get()
        let swap = try operations(of: try #require(transactions.last))
        #expect(swap.count == 2)
        // The wait compares the full map that was read, so a concurrent change
        // to any key (another claim included) aborts the swap.
        #expect(swap[0]["op"] as? String == "wait")
        #expect(swap[0]["until"] as? String == "==")
        let rows = try #require(swap[0]["rows"] as? [[String: Any]])
        let map = try #require(rows.first?["external_ids"] as? [Any])
        let pairs = try #require(map.last as? [[String]])
        #expect(Set(pairs.map { $0.joined(separator: "=") }) == ["\(key)=3", "other=x"])
        #expect(swap[1]["op"] as? String == "mutate")
    }

    @Test("A lost swap is re-read and decided again")
    func lostSwapIsRetried() async throws {
        let (manager, recorded) = try await connectedManager(answering: [
            globalRow([key: "3"]),
            [["error": "timed out", "details": "\"wait\" timed out"]],
            globalRow([key: "8"]),
        ])
        let claim = try await manager.claimWriterEpoch(7, key: key)
        try await manager.disconnect()

        // The race was lost to a newer writer, which the re-read finds.
        #expect(claim == .superseded(by: 8))
        #expect(try await recorded.get().count == 3)
    }

    @Test("A database without NB_Global gets one, guarded on the table being empty")
    func missingGlobalRowIsInserted() async throws {
        let (manager, recorded) = try await connectedManager(answering: [
            [["rows": [Any]()]],
            [[String: Any](), ["uuid": ["uuid", globalUUID]]],
        ])
        let claim = try await manager.claimWriterEpoch(7, key: key)
        try await manager.disconnect()

        #expect(claim == .claimed(previous: nil))
        let insert = try operations(of: try #require(try await recorded.get().last))
        #expect(insert.map { $0["op"] as? String } == ["wait", "insert"])
        #expect(insert[0]["until"] as? String == "==")
    }
}
