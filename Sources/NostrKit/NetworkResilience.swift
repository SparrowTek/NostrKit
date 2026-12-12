import Foundation
import CoreNostr

/// Configuration for network resilience features
public struct ResilienceConfiguration: Sendable {
    /// Initial reconnection delay in seconds
    public let initialDelay: TimeInterval
    
    /// Maximum reconnection delay in seconds
    public let maxDelay: TimeInterval
    
    /// Multiplier for exponential backoff
    public let backoffMultiplier: Double
    
    /// Jitter factor (0.0 to 1.0) for randomizing delays
    public let jitterFactor: Double
    
    /// The most attempts made in a row to reach a relay before it is given
    /// up on.
    ///
    /// A relay counts as reached when a connection to it has lasted a few
    /// seconds. One that lets a client in only to drop it at once uses up
    /// attempts like one that cannot be dialed.
    public let maxAttempts: Int
    
    /// Seconds between heartbeats; `0` turns the heartbeat off
    public let heartbeatInterval: TimeInterval
    
    /// Heartbeat timeout in seconds
    public let heartbeatTimeout: TimeInterval
    
    /// Whether to automatically resubscribe after reconnection
    public let autoResubscribe: Bool
    
    public init(
        initialDelay: TimeInterval = 1.0,
        maxDelay: TimeInterval = 60.0,
        backoffMultiplier: Double = 2.0,
        jitterFactor: Double = 0.3,
        maxAttempts: Int = 10,
        heartbeatInterval: TimeInterval = 30.0,
        heartbeatTimeout: TimeInterval = 10.0,
        autoResubscribe: Bool = true
    ) {
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.backoffMultiplier = backoffMultiplier
        self.jitterFactor = jitterFactor
        self.maxAttempts = maxAttempts
        self.heartbeatInterval = heartbeatInterval
        self.heartbeatTimeout = heartbeatTimeout
        self.autoResubscribe = autoResubscribe
    }
    
    /// Default configuration with reasonable values
    public static let `default` = ResilienceConfiguration()
    
    /// Aggressive configuration for unreliable networks
    public static let aggressive = ResilienceConfiguration(
        initialDelay: 0.5,
        maxDelay: 30.0,
        backoffMultiplier: 1.5,
        jitterFactor: 0.5,
        maxAttempts: 20,
        heartbeatInterval: 20.0,
        heartbeatTimeout: 5.0,
        autoResubscribe: true
    )
    
    /// Conservative configuration for stable networks
    public static let conservative = ResilienceConfiguration(
        initialDelay: 2.0,
        maxDelay: 120.0,
        backoffMultiplier: 3.0,
        jitterFactor: 0.2,
        maxAttempts: 5,
        heartbeatInterval: 60.0,
        heartbeatTimeout: 15.0,
        autoResubscribe: true
    )

    /// The shortest wait between two attempts, whatever the other values say.
    private static let minimumDelay: TimeInterval = 0.1

    /// How long to wait before reconnection attempt `attempt`, counted from 1.
    ///
    /// The wait starts at ``initialDelay`` and is multiplied by
    /// ``backoffMultiplier`` for every attempt that came before, up to
    /// ``maxDelay``. It is then moved up or down at random by at most
    /// ``jitterFactor`` of itself, so that clients which lost a relay at the
    /// same moment do not all come back to it at the same moment.
    public func delay(forAttempt attempt: Int) -> TimeInterval {
        let earlierAttempts = Double(max(attempt, 1) - 1)
        let delay = min(initialDelay * pow(backoffMultiplier, earlierAttempts), maxDelay)

        let spread = delay * min(max(jitterFactor, 0), 1)
        guard spread > 0 else { return max(delay, Self.minimumDelay) }
        return max(delay + Double.random(in: -spread...spread), Self.minimumDelay)
    }
}

/// Counts reconnection attempts and says how long to wait before each.
///
/// The waits are those of ``ResilienceConfiguration/delay(forAttempt:)``.
public actor BackoffManager {
    private let config: ResilienceConfiguration
    private var attemptCount = 0
    
    public init(config: ResilienceConfiguration) {
        self.config = config
    }
    
    /// Counts one more attempt and returns how long to wait before it, or
    /// `nil` once ``ResilienceConfiguration/maxAttempts`` have been made.
    public func nextDelay() -> TimeInterval? {
        guard attemptCount < config.maxAttempts else { return nil }
        
        attemptCount += 1
        return config.delay(forAttempt: attemptCount)
    }
    
    /// Starts counting again, as after a connection that held.
    public func reset() {
        attemptCount = 0
    }
    
    /// How many attempts have been counted since the last ``reset()``.
    public var attempts: Int {
        attemptCount
    }
    
    /// Whether every attempt the configuration allows has been made.
    public var isExhausted: Bool {
        attemptCount >= config.maxAttempts
    }
}

/// Manages heartbeat/ping-pong for connection health monitoring
public actor HeartbeatManager {
    private let config: ResilienceConfiguration
    private var pingTask: Task<Void, Never>?
    private var lastPongReceived: Date?
    private var isMonitoring = false
    
    /// Callback when heartbeat timeout is detected
    public var onTimeout: (() async -> Void)?
    
    public init(config: ResilienceConfiguration) {
        self.config = config
    }
    
    /// Sets the timeout handler
    public func setTimeoutHandler(_ handler: @escaping () async -> Void) {
        onTimeout = handler
    }
    
    /// Starts heartbeat monitoring
    public func start(
        sendPing: @escaping () async throws -> Void,
        checkConnection: @escaping () async -> Bool
    ) {
        guard !isMonitoring else { return }
        isMonitoring = true
        lastPongReceived = Date()
        
        pingTask = Task {
            while !Task.isCancelled && isMonitoring {
                do {
                    try await Task.sleep(for: .seconds(config.heartbeatInterval))
                    
                    guard isMonitoring else { break }
                    
                    // Check if we've received a pong recently
                    if let lastPong = lastPongReceived {
                        let timeSinceLastPong = Date().timeIntervalSince(lastPong)
                        if timeSinceLastPong > config.heartbeatTimeout + config.heartbeatInterval {
                            // Heartbeat timeout detected
                            await onTimeout?()
                            break
                        }
                    }
                    
                    // Send ping
                    if await checkConnection() {
                        try await sendPing()
                    } else {
                        break
                    }
                    
                } catch {
                    // Error sending ping, connection might be broken
                    if isMonitoring {
                        await onTimeout?()
                    }
                    break
                }
            }
        }
    }
    
    /// Records that a pong was received
    public func recordPong() {
        lastPongReceived = Date()
    }
    
    /// Stops heartbeat monitoring
    public func stop() {
        isMonitoring = false
        pingTask?.cancel()
        pingTask = nil
        lastPongReceived = nil
    }
    
    /// Returns the time since last pong
    public var timeSinceLastPong: TimeInterval? {
        guard let lastPong = lastPongReceived else { return nil }
        return Date().timeIntervalSince(lastPong)
    }
}

/// Manages subscription state for automatic resubscription
public actor SubscriptionStateManager {
    public struct SubscriptionInfo: Sendable {
        public let filters: [Filter]
        public let timestamp: Date
    }
    
    private var activeSubscriptions: [String: SubscriptionInfo] = [:]
    
    public init() {}
    
    /// Records a subscription
    public func recordSubscription(id: String, filters: [Filter]) {
        activeSubscriptions[id] = SubscriptionInfo(filters: filters, timestamp: Date())
    }
    
    /// Removes a subscription
    public func removeSubscription(id: String) {
        activeSubscriptions.removeValue(forKey: id)
    }
    
    /// Returns all active subscriptions
    public func getAllSubscriptions() -> [(id: String, filters: [Filter], timestamp: Date)] {
        activeSubscriptions.map { (id, value) in
            (id: id, filters: value.filters, timestamp: value.timestamp)
        }
    }
    
    /// Clears all subscriptions
    public func clearAll() {
        activeSubscriptions.removeAll()
    }
    
    /// Returns the count of active subscriptions
    public var count: Int {
        activeSubscriptions.count
    }
    
    /// Prunes subscriptions older than the specified age
    public func pruneOldSubscriptions(olderThan age: TimeInterval) {
        let cutoff = Date().addingTimeInterval(-age)
        activeSubscriptions = activeSubscriptions.filter { _, value in
            value.timestamp > cutoff
        }
    }
}

/// Connection state for relay connections
public enum ConnectionState: Sendable {
    case disconnected
    case connecting(attempt: Int)
    case connected(since: Date)
    case reconnecting(attempt: Int, nextRetry: Date)
    case failed(reason: String)
    
    public var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }
}

/// What a ``ResilientRelayService`` has been through.
public struct ResilienceStatistics: Sendable {
    /// How many times a lost connection was dialed again, whatever came of it.
    public var totalReconnections: Int
    
    /// How many of those attempts brought the connection back.
    public var successfulReconnections: Int
    
    /// How many of them did not.
    public var failedReconnections: Int
    
    /// How many times the relay was asked whether it is still there.
    public var totalHeartbeatsSent: Int
    
    /// How many of those questions it answered.
    public var totalHeartbeatsReceived: Int
    
    /// How long a successful reconnection took on average, in seconds, not
    /// counting the wait before it. `nil` until there has been one.
    public var averageReconnectionTime: TimeInterval?
    
    /// When the connection was last lost.
    public var lastDisconnection: Date?
    
    /// When it was last brought back.
    public var lastReconnection: Date?
    
    /// How long the present connection has been up, in seconds; `nil` while
    /// there is none.
    public var currentUptime: TimeInterval?
    
    public init(
        totalReconnections: Int = 0,
        successfulReconnections: Int = 0,
        failedReconnections: Int = 0,
        totalHeartbeatsSent: Int = 0,
        totalHeartbeatsReceived: Int = 0,
        averageReconnectionTime: TimeInterval? = nil,
        lastDisconnection: Date? = nil,
        lastReconnection: Date? = nil,
        currentUptime: TimeInterval? = nil
    ) {
        self.totalReconnections = totalReconnections
        self.successfulReconnections = successfulReconnections
        self.failedReconnections = failedReconnections
        self.totalHeartbeatsSent = totalHeartbeatsSent
        self.totalHeartbeatsReceived = totalHeartbeatsReceived
        self.averageReconnectionTime = averageReconnectionTime
        self.lastDisconnection = lastDisconnection
        self.lastReconnection = lastReconnection
        self.currentUptime = currentUptime
    }
}
