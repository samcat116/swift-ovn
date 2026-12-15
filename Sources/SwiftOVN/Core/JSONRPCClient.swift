#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import NIO
import Logging

/// Speaks JSON-RPC over an `OVSDBTransport`.
///
/// Every throwing method is `throws(OVNManagerError)`. This is where that
/// contract starts: the transport below throws untyped — it surfaces NIO channel
/// and TLS failures — and `JSONValueEncoder` throws `EncodingError`, so every
/// transport call and every parameter encode here is wrapped.
public actor JSONRPCClient {
    private let connection: any OVSDBTransport
    private let logger: Logger
    private var requestId: Int = 0

    /// See `OVSDBSocketConnection.init(remotes:reconnect:leaderOnlyDatabase:…)`
    /// for what the cluster parameters mean.
    public init(
        remotes: OVSDBRemotes,
        reconnect: OVSDBReconnectPolicy = .default,
        leaderOnlyDatabase: String? = nil,
        eventLoopGroup: EventLoopGroup? = nil,
        logger: Logger? = nil
    ) {
        self.connection = OVSDBSocketConnection(
            remotes: remotes,
            reconnect: reconnect,
            leaderOnlyDatabase: leaderOnlyDatabase,
            eventLoopGroup: eventLoopGroup,
            logger: logger
        )
        self.logger = logger ?? Logger(label: "ovn-manager.jsonrpc-client")
    }

    public init(
        endpoint: OVSDBEndpoint,
        reconnect: OVSDBReconnectPolicy = .default,
        leaderOnlyDatabase: String? = nil,
        eventLoopGroup: EventLoopGroup? = nil,
        logger: Logger? = nil
    ) {
        self.init(
            remotes: OVSDBRemotes(endpoint),
            reconnect: reconnect,
            leaderOnlyDatabase: leaderOnlyDatabase,
            eventLoopGroup: eventLoopGroup,
            logger: logger
        )
    }

    public init(socketPath: String, eventLoopGroup: EventLoopGroup? = nil, logger: Logger? = nil) {
        self.init(endpoint: .unix(path: socketPath), eventLoopGroup: eventLoopGroup, logger: logger)
    }

    /// Runs the client over a caller-supplied transport (e.g. a mock in tests).
    public init(transport: any OVSDBTransport, logger: Logger? = nil) {
        self.connection = transport
        self.logger = logger ?? Logger(label: "ovn-manager.jsonrpc-client")
    }
    
    public func connect() async throws(OVNManagerError) {
        logger.info("JSONRPCClient: Starting connection process...")
        do {
            try await connection.connect()
        } catch {
            throw OVNManagerError.wrapping(error) { .connectionFailed("Failed to connect: \($0)") }
        }
        logger.info("JSONRPCClient: Connection established successfully")
    }

    public func disconnect() async throws(OVNManagerError) {
        do {
            try await connection.disconnect()
        } catch {
            throw OVNManagerError.wrapping(error) { .connectionFailed("Failed to disconnect: \($0)") }
        }
    }
    
    nonisolated public var isConnected: Bool {
        return connection.isConnectionActive
    }

    /// See `OVSDBSocketConnection.connectionState`.
    nonisolated public var connectionState: OVSDBConnectionState {
        return connection.connectionState
    }

    /// See `OVSDBSocketConnection.connectionStates()`.
    nonisolated public func connectionStates() -> AsyncStream<OVSDBConnectionState> {
        return connection.connectionStates()
    }

    /// The transport's raw notification events, including the `.reconnected`
    /// event that says server-side monitor state was lost.
    ///
    /// `monitorUpdates()` is the typed view of the same stream; this is here for
    /// callers that track monitors themselves and have to re-create them after a
    /// reconnect — which is exactly what `OVSDBConnection` does with it.
    nonisolated public func notificationEvents() -> AsyncStream<JSONRPCNotificationEvent> {
        return connection.notificationEvents()
    }
    
    private func nextRequestId() -> Int {
        requestId += 1
        return requestId
    }
    
    // MARK: - Generic JSON-RPC Methods
    
    /// Sends a request and awaits its response.
    ///
    /// `onRequestID` is handed the id this call was assigned, from inside the
    /// actor and before the request is written. It exists so a caller can
    /// `cancel(requestID:)` a long-running request from another task: ids are
    /// allocated here, so there is no other way to learn one.
    public func call<T: Codable & Sendable>(
        method: String,
        params: JSONRPCParams? = nil,
        responseType: T.Type,
        onRequestID: (@Sendable (JSONRPCIdentifier) -> Void)? = nil
    ) async throws(OVNManagerError) -> T {
        let id = JSONRPCIdentifier.number(nextRequestId())
        let request = JSONRPCRequest(method: method, params: params, id: id)

        logger.debug("Sending JSON-RPC request: \(method) with ID: \(id)")

        logger.debug("Connection active before send: \(connection.isConnectionActive)")

        onRequestID?(id)

        // One operation: the transport registers its interest in `id` before it
        // writes, so a reply that arrives immediately cannot be missed.
        let response: JSONRPCResponse<T>
        do {
            response = try await connection.sendRequest(
                request,
                id: id,
                responseType: JSONRPCResponse<T>.self
            )
        } catch {
            // The transport already reports its own failures as
            // `OVNManagerError` (timeout, closed connection, response
            // decoding); anything left is a channel-level failure it forwarded
            // verbatim.
            throw OVNManagerError.wrapping(error) { .connectionFailed("Failed to complete '\(method)' request: \($0)") }
        }

        logger.debug("Received response for request ID: \(id)")

        if let error = response.error {
            logger.error("JSON-RPC error response: \(error.message)")
            throw OVNManagerError.rpcError(error)
        }
        
        guard let result = response.result else {
            throw OVNManagerError.invalidResponse("No result in response")
        }
        
        return result
    }
    
    public func notify(method: String, params: JSONRPCParams? = nil) async throws(OVNManagerError) {
        let request = JSONRPCRequest(method: method, params: params, id: nil)

        logger.debug("Sending JSON-RPC notification: \(method)")

        do {
            try await connection.send(request)
        } catch {
            throw OVNManagerError.wrapping(error) { .connectionFailed("Failed to send '\(method)' notification: \($0)") }
        }
    }

    /// Encodes a request parameter, wrapping the `EncodingError` a general
    /// `Encoder` throws into `encodingError`.
    private func encodeParameter<T: Encodable>(_ value: T) throws(OVNManagerError) -> JSONValue {
        do {
            return try JSONValueEncoder.encode(value)
        } catch {
            throw OVNManagerError.wrapping(error) { .encodingError($0) }
        }
    }

    // MARK: - OVSDB Specific Methods

    public func echo() async throws(OVNManagerError) -> [String] {
        logger.info("Performing echo test...")
        let params = JSONRPCParams.array([.string("echo")])
        let result = try await call(
            method: "echo",
            params: params,
            responseType: [String].self
        )
        logger.info("Echo test completed successfully")
        return result
    }
    
    public func listDatabases() async throws(OVNManagerError) -> [String] {
        logger.info("Listing databases...")
        // Explicitly empty rather than absent: RFC 7047 §4.1.1 gives list_dbs
        // `"params": []`, and a request is specified to carry the member, so a
        // server is free to reject one that omits it.
        let result = try await call(
            method: "list_dbs",
            params: .array([]),
            responseType: [String].self
        )
        logger.info("Found \(result.count) databases: \(result)")
        return result
    }
    
    public func getSchema(database: String) async throws(OVNManagerError) -> JSONValue {
        let params = JSONRPCParams.array([.string(database)])
        return try await call(
            method: "get_schema",
            params: params,
            responseType: JSONValue.self
        )
    }
    
    /// Runs `operations` as one transaction (RFC 7047 §4.1.3).
    ///
    /// Pass `onRequestID` to learn the request's id while it is in flight, so
    /// it can be given to `cancel(requestID:)`.
    ///
    /// When the calling task runs inside an `OVSDBWriteFence` for `database`
    /// and `operations` write, the fence's guard operations are appended to
    /// the transaction. Their results are removed from the returned array, so
    /// it reads exactly as it would without the fence, and a failed guard
    /// throws `OVNManagerError.writeFenced`.
    public func transact(
        database: String,
        operations: [OVSDBOperation],
        onRequestID: (@Sendable (JSONRPCIdentifier) -> Void)? = nil
    ) async throws(OVNManagerError) -> [JSONValue] {
        let guards = OVSDBWriteFence.current?.guardOperations(for: operations, in: database) ?? []
        var paramsArray: [JSONValue] = [.string(database)]

        for operation in operations + guards {
            paramsArray.append(try encodeParameter(operation))
        }

        let params = JSONRPCParams.array(paramsArray)

        let results = try await call(
            method: "transact",
            params: params,
            responseType: [JSONValue].self,
            onRequestID: onRequestID
        )
        guard !guards.isEmpty else { return results }
        return try Self.removingFenceResults(results, operationCount: operations.count, guardCount: guards.count)
    }

    /// Strips the results of `guardCount` fence operations that followed the
    /// caller's `operationCount` operations, throwing `writeFenced` if one of
    /// them failed.
    ///
    /// A guard that failed means the server committed nothing (RFC 7047
    /// §4.1.3). Anything after the guards is kept and moved up: ovsdb-server
    /// reports a failed commit as one extra error element past the last
    /// operation, and callers look for it there.
    static func removingFenceResults(
        _ results: [JSONValue],
        operationCount: Int,
        guardCount: Int
    ) throws(OVNManagerError) -> [JSONValue] {
        let guardRange = operationCount..<min(operationCount + guardCount, results.count)
        if !guardRange.isEmpty {
            for result in results[guardRange] {
                guard case .object(let object) = result, case .string(let error)? = object["error"] else {
                    continue
                }
                var message = "transaction rejected by write fence: \(error)"
                if case .string(let details)? = object["details"] {
                    message += " (\(details))"
                }
                throw OVNManagerError.writeFenced(message)
            }
        }
        var kept = Array(results.prefix(operationCount))
        if results.count > operationCount + guardCount {
            kept.append(contentsOf: results[(operationCount + guardCount)...])
        }
        return kept
    }

    /// Asks the server to abandon the request identified by `requestID`
    /// (RFC 7047 §4.1.4) — the way to give up on a `transact` that is blocked
    /// behind a `wait` operation instead of holding the connection until it
    /// times out.
    ///
    /// A notification, not a request: nothing replies to the cancel itself.
    /// What completes the caller still awaiting the cancelled request is that
    /// request's own reply, which comes back as a `canceled` error if the
    /// cancellation won the race and as the normal result if it did not.
    public func cancel(requestID: JSONRPCIdentifier) async throws(OVNManagerError) {
        // Sent with an explicit null id, the form RFC 7047 §4.1.4 shows for a
        // notification, rather than by omitting the member.
        let request = JSONRPCRequest(
            method: "cancel",
            params: .array([requestID.jsonValue]),
            id: .null
        )

        logger.debug("Cancelling in-flight request \(requestID)")

        do {
            try await connection.send(request)
        } catch {
            throw OVNManagerError.wrapping(error) { .connectionFailed("Failed to send 'cancel' notification: \($0)") }
        }
    }
    
    public func monitor(
        database: String,
        monitorId: String,
        requests: [String: OVSDBMonitorRequest]
    ) async throws(OVNManagerError) -> JSONValue {
        let requestsValue = try encodeParameter(requests)

        let params = JSONRPCParams.array([
            .string(database),
            .string(monitorId),
            requestsValue
        ])
        
        return try await call(
            method: "monitor",
            params: params,
            responseType: JSONValue.self
        )
    }
    
    /// `monitor_cond` (ovsdb-server(7)): as `monitor`, but each table request may
    /// carry `where` conditions the server filters rows by, and row changes
    /// arrive as `update2` notifications.
    ///
    /// Returns the initial `<table-updates2>` — the matching rows, each as an
    /// `initial` row update.
    public func monitorCond(
        database: String,
        monitorId: String,
        requests: [String: OVSDBMonitorRequest]
    ) async throws(OVNManagerError) -> JSONValue {
        let requestsValue = try encodeParameter(requests)

        let params = JSONRPCParams.array([
            .string(database),
            .string(monitorId),
            requestsValue
        ])

        return try await call(
            method: OVSDBMonitorMethod.monitorCond.rpcMethod,
            params: params,
            responseType: JSONValue.self
        )
    }

    /// `monitor_cond_since` (ovsdb-server(7)): a `monitor_cond` that resumes from
    /// a transaction id, so a reconnecting client is sent a delta instead of the
    /// whole database. Row changes arrive as `update3` notifications, each
    /// carrying the transaction id to resume from next.
    ///
    /// `found` is false when the server could not resume from
    /// `lastTransactionId` — it has been compacted away, or this is a different
    /// server in the cluster — in which case the returned `<table-updates2>` is a
    /// complete snapshot and the caller must discard whatever state it hoped to
    /// resume.
    public func monitorCondSince(
        database: String,
        monitorId: String,
        requests: [String: OVSDBMonitorRequest],
        since lastTransactionId: String = OVSDBMonitorMethod.initialTransactionId
    ) async throws(OVNManagerError) -> (found: Bool, lastTransactionId: String, tableUpdates: JSONValue) {
        let requestsValue = try encodeParameter(requests)

        let params = JSONRPCParams.array([
            .string(database),
            .string(monitorId),
            requestsValue,
            .string(lastTransactionId)
        ])

        let result = try await call(
            method: OVSDBMonitorMethod.monitorCondSince.rpcMethod,
            params: params,
            responseType: JSONValue.self
        )

        guard case .array(let parts) = result,
              parts.count >= 3,
              case .boolean(let found) = parts[0],
              case .string(let transactionId) = parts[1] else {
            throw OVNManagerError.invalidResponse(
                "monitor_cond_since reply is not [found, last-txn-id, table-updates2]: \(result)"
            )
        }

        return (found: found, lastTransactionId: transactionId, tableUpdates: parts[2])
    }

    /// `monitor_cond_change` (ovsdb-server(7)): replaces the `where` conditions of
    /// a running conditional monitor in place. Rows that newly match arrive as
    /// inserts and rows that stopped matching as deletes, without the full
    /// resynchronization that cancelling the monitor and starting another costs.
    ///
    /// Only conditions can be changed: ovsdb-server parses a
    /// `<monitor-cond-update-request>` strictly and takes nothing but `where`.
    /// Passing an empty condition list for a table makes it match every row
    /// again.
    public func monitorCondChange(
        monitorId: String,
        newMonitorId: String? = nil,
        conditions: [String: [OVSDBCondition]]
    ) async throws(OVNManagerError) {
        let requests = conditions.mapValues { MonitorConditionChange(whereConditions: $0) }
        let requestsValue = try encodeParameter(requests)

        let params = JSONRPCParams.array([
            .string(monitorId),
            .string(newMonitorId ?? monitorId),
            requestsValue
        ])

        // The server replies with the string "ok"; there is nothing in it to
        // check that the absence of an error has not already established.
        _ = try await call(
            method: "monitor_cond_change",
            params: params,
            responseType: JSONValue.self
        )
    }

    /// One table's entry in a `monitor_cond_change`'s
    /// `<monitor-cond-update-requests>`.
    private struct MonitorConditionChange: Encodable {
        let whereConditions: [OVSDBCondition]

        private enum CodingKeys: String, CodingKey {
            case whereConditions = "where"
        }
    }

    public func cancelMonitor(monitorId: String) async throws(OVNManagerError) {
        let params = JSONRPCParams.array([.string(monitorId)])

        // RFC 7047 §4.1.7: monitor_cancel is a request; the server replies
        // with an empty result once the monitor is torn down.
        _ = try await call(
            method: "monitor_cancel",
            params: params,
            responseType: JSONValue.self
        )
    }

    // MARK: - Locking

    /// Requests ownership of the lock named `id` (RFC 7047 §4.1.8).
    ///
    /// Returns true when this connection owns the lock as of the reply. False
    /// means the request is *queued* behind the current owner, not that it
    /// failed: ownership arrives later as a `locked` notification on
    /// `lockUpdates()`, and stays queued until then or until `unlock(id:)`.
    ///
    /// Ownership can be taken away at any time by another client's
    /// `steal(id:)`, so a writer that holds a lock should still make its
    /// transactions conditional on it with `OVSDBOperation.assert(lock:)`.
    /// Locks are per-connection and released when the connection drops.
    @discardableResult
    public func lock(id: String) async throws(OVNManagerError) -> Bool {
        logger.info("Requesting OVSDB lock '\(id)'")
        return try await lockRequest(method: "lock", id: id)
    }

    /// Takes ownership of the lock named `id` away from its current owner
    /// (RFC 7047 §4.1.8), which is told with a `stolen` notification.
    ///
    /// Returns true — a steal is granted immediately — unless the server
    /// answers otherwise; the boolean is reported rather than assumed.
    @discardableResult
    public func steal(id: String) async throws(OVNManagerError) -> Bool {
        logger.info("Stealing OVSDB lock '\(id)'")
        return try await lockRequest(method: "steal", id: id)
    }

    /// Releases the lock named `id`, or withdraws a queued request for it
    /// (RFC 7047 §4.1.8).
    public func unlock(id: String) async throws(OVNManagerError) {
        logger.info("Releasing OVSDB lock '\(id)'")
        _ = try await call(
            method: "unlock",
            params: .array([.string(id)]),
            responseType: JSONValue.self
        )
    }

    /// Issues a `lock`/`steal` request and reads the `locked` member out of the
    /// `{"locked": <boolean>}` reply both share.
    private func lockRequest(method: String, id: String) async throws(OVNManagerError) -> Bool {
        let result = try await call(
            method: method,
            params: .array([.string(id)]),
            responseType: JSONValue.self
        )

        guard case .object(let object) = result,
              case .boolean(let locked)? = object["locked"] else {
            throw OVNManagerError.invalidResponse("'\(method)' reply has no boolean 'locked' member: \(result)")
        }
        return locked
    }

    // MARK: - Server and Session
    //
    // `set_db_change_aware`, `get_server_id` and `convert` are ovsdb-server's
    // own additions to the RFC 7047 method set, documented in ovsdb-server(7)
    // rather than in the RFC — which is also why a server that predates them
    // answers with an "unknown method" error rather than ignoring them.

    /// Declares whether this connection wants to be told about databases being
    /// added and removed.
    ///
    /// A clustered ovsdb-server adds and removes databases while clients are
    /// connected, and only tells the ones that asked. This is also what a
    /// client monitoring the `_Server` database wants, since the whole point of
    /// that monitor is to follow the set of databases and their cluster state.
    public func setDatabaseChangeAware(_ aware: Bool) async throws(OVNManagerError) {
        _ = try await call(
            method: "set_db_change_aware",
            params: .array([.boolean(aware)]),
            responseType: JSONValue.self
        )
    }

    /// The UUID identifying the server on the other end of this connection.
    ///
    /// Distinguishes which member of a cluster a connection landed on — the
    /// same address can be answered by a different member after a reconnect.
    public func getServerID() async throws(OVNManagerError) -> String {
        return try await call(
            method: "get_server_id",
            params: .array([]),
            responseType: String.self
        )
    }

    /// Converts `database` to `schema`, migrating the data it holds.
    ///
    /// A cluster-wide, destructive operation: the server applies the new schema
    /// to the stored data, dropping whatever the new schema has no place for.
    public func convert(database: String, schema: JSONValue) async throws(OVNManagerError) {
        logger.info("Converting database \(database) to a new schema")
        _ = try await call(
            method: "convert",
            params: .array([.string(database), schema]),
            responseType: JSONValue.self
        )
    }

    // MARK: - Monitoring Stream

    /// Streams `update` notifications as `(monitorId, tableUpdates)` pairs.
    ///
    /// Plain `monitor` only: a conditional monitor's `update2`/`update3`
    /// notifications are not delivered here — use `monitorNotifications()`.
    ///
    /// Subscribe *before* calling `monitor(...)` so no update is missed; the
    /// underlying stream buffers notifications between iterations. The stream
    /// has no idle timeout — it lives until the connection closes or the
    /// consumer cancels.
    ///
    /// Buffering is bounded (`OVSDBSocketConnection.notificationBufferSize`).
    /// A consumer that falls further behind than that would otherwise make the
    /// client buffer without limit, so instead the stream throws
    /// `OVNManagerError.notificationsDropped`: updates were lost, and the only
    /// correct recovery is to restart the monitor for a fresh snapshot.
    ///
    /// The stream also throws `OVNManagerError.monitorInterrupted` when the
    /// transport reconnects, because monitors live in the server's
    /// per-connection state and did not survive it. This client does not track
    /// monitors, so re-creating them is the caller's job — use
    /// `OVSDBConnection`, which does track them, for a stream that carries on
    /// across a reconnect instead.
    ///
    /// Everything this stream can fail with is an `OVNManagerError`, but the
    /// failure type stays `any Error`: every `AsyncThrowingStream` initializer
    /// is constrained to `Failure == any Error`, so a typed-failure stream
    /// cannot be built. Match on `OVNManagerError` in the `catch`.
    nonisolated public func monitorUpdates() -> AsyncThrowingStream<(String, JSONValue), Error> {
        return notificationStream { notification in
            guard notification.method == OVSDBMonitorMethod.monitor.notificationMethod,
                  case .array(let paramsArray)? = notification.params,
                  paramsArray.count >= 2,
                  case .string(let monitorId) = paramsArray[0] else {
                return nil
            }
            return (monitorId, paramsArray[1])
        }
    }

    /// Streams the `locked` and `stolen` notifications that report this
    /// connection gaining or losing an OVSDB lock.
    ///
    /// Create the stream *before* calling `lock(id:)`, or the promotion of a
    /// queued request can land before there is anything subscribed to see it.
    /// Notifications for every lock this connection has asked for arrive here;
    /// filter on `lockID` if it holds more than one.
    ///
    /// Failure behaves as `monitorUpdates()`: dropped notifications end the
    /// stream with `OVNManagerError.notificationsDropped` rather than leaving
    /// the consumer believing a stale ownership state.
    nonisolated public func lockUpdates() -> AsyncThrowingStream<OVSDBLockNotification, Error> {
        return notificationStream { OVSDBLockNotification($0) }
    }

    /// Streams every monitor notification — `update`, `update2` and `update3` —
    /// tagged with the method that produced it, with the row payload left
    /// unparsed.
    ///
    /// Use this rather than `monitorUpdates()` for a monitor started with
    /// `monitor_cond` or `monitor_cond_since`: those report changes as `update2`
    /// and `update3`, which `monitorUpdates()` filters out, and only `update3`
    /// carries the transaction id a later `monitor_cond_since` resumes from.
    ///
    /// The subscription and buffering rules are `monitorUpdates()`': subscribe
    /// before starting the monitor, and a consumer that falls further behind than
    /// `OVSDBSocketConnection.notificationBufferSize` gets
    /// `OVNManagerError.notificationsDropped`.
    nonisolated public func monitorNotifications() -> AsyncThrowingStream<OVSDBMonitorNotification, Error> {
        return notificationStream { OVSDBMonitorNotification($0) }
    }

    /// Builds one bounded stream over the transport's notifications, keeping the
    /// notifications `transform` maps to a value and skipping the rest.
    ///
    /// The gap handling is the point of sharing this: a `dropped` event and a
    /// rejected `yield` both have to finish the stream with
    /// `notificationsDropped`, and a reconnect with `monitorInterrupted`, so that
    /// every public monitor stream fails the same way rather than each
    /// re-deriving it.
    private nonisolated func notificationStream<Element: Sendable>(
        _ transform: @escaping @Sendable (JSONRPCNotification) -> Element?
    ) -> AsyncThrowingStream<Element, Error> {
        let events = connection.notificationEvents()
        return AsyncThrowingStream(
            bufferingPolicy: .bufferingOldest(OVSDBSocketConnection.notificationBufferSize)
        ) { continuation in
            let task = Task {
                for await event in events {
                    switch event {
                    case .dropped(let count):
                        continuation.finish(throwing: OVNManagerError.notificationsDropped(count: count))
                        return
                    case .reconnected:
                        // Monitors and locks live in the server's per-connection
                        // state, so nothing this stream was following survived —
                        // and this layer does not track what it was, so it
                        // cannot put any of it back. `OVSDBConnection` does; a
                        // stream from there survives a reconnect.
                        continuation.finish(throwing: OVNManagerError.monitorInterrupted(
                            """
                            The OVSDB connection was re-established: the monitors and locks of the \
                            previous session are gone, and the changes made while it was down were \
                            reported to nobody. Re-create them and re-read the rows.
                            """
                        ))
                        return
                    case .notification(let notification):
                        guard let element = transform(notification) else { continue }
                        // `.bufferingOldest` keeps the elements already buffered
                        // and rejects this one, so the consumer sees an unbroken
                        // run followed by the error rather than a silent gap.
                        if case .dropped = continuation.yield(element) {
                            continuation.finish(throwing: OVNManagerError.notificationsDropped(count: 1))
                            return
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
