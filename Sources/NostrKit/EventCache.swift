import Foundation
import CoreNostr

/// A cache for storing and retrieving NOSTR events with configurable persistence options.
///
/// EventCache provides efficient storage and retrieval of events with support for:
/// - In-memory caching with LRU eviction
/// - Optional disk persistence
/// - Event deduplication
/// - Query optimization
/// - Automatic expiration of old events
///
/// ## Example
/// ```swift
/// let cache = EventCache(configuration: .persistent(directory: cacheDirectory))
/// 
/// // Store an event
/// try await cache.store(event)
/// 
/// // Retrieve events by ID
/// if let event = await cache.event(id: eventId) {
///     print("Found event: \(event.content)")
/// }
/// 
/// // Query events
/// let textNotes = await cache.query(filter: Filter(kinds: [.textNote], limit: 50))
/// ```
public actor EventCache {
    
    // MARK: - Types
    
    /// Configuration for the event cache
    public struct Configuration: Sendable {
        /// Maximum number of events to keep in memory
        public let maxMemoryEvents: Int
        
        /// How long an event stays in the cache after it was put there, in
        /// seconds.
        ///
        /// It is the cached copy that goes stale, not the event: a profile
        /// last changed two years ago is as cacheable as a note from this
        /// morning, and each is dropped this long after it was cached.
        public let maxEventAge: TimeInterval
        
        /// Persistence mode
        public let persistence: PersistenceMode
        
        /// Whether to automatically clean up expired events
        public let autoCleanup: Bool
        
        /// Cleanup interval in seconds
        public let cleanupInterval: TimeInterval
        
        /// Creates a memory-only cache configuration
        public static func memory(maxEvents: Int = 10_000) -> Configuration {
            Configuration(
                maxMemoryEvents: maxEvents,
                maxEventAge: 86400 * 30, // 30 days
                persistence: .memory,
                autoCleanup: true,
                cleanupInterval: 3600 // 1 hour
            )
        }
        
        /// Creates a persistent cache configuration
        public static func persistent(
            directory: URL,
            maxMemoryEvents: Int = 5_000,
            maxDiskSize: Int64 = 100_000_000 // 100MB
        ) -> Configuration {
            Configuration(
                maxMemoryEvents: maxMemoryEvents,
                maxEventAge: 86400 * 90, // 90 days
                persistence: .disk(directory: directory, maxSize: maxDiskSize),
                autoCleanup: true,
                cleanupInterval: 3600 // 1 hour
            )
        }
        
        public init(
            maxMemoryEvents: Int,
            maxEventAge: TimeInterval,
            persistence: PersistenceMode,
            autoCleanup: Bool,
            cleanupInterval: TimeInterval
        ) {
            self.maxMemoryEvents = maxMemoryEvents
            self.maxEventAge = maxEventAge
            self.persistence = persistence
            self.autoCleanup = autoCleanup
            self.cleanupInterval = cleanupInterval
        }
    }
    
    /// Persistence mode for the cache
    public enum PersistenceMode: Sendable {
        case memory
        
        /// Events are also kept as files in `directory`, one per event, named
        /// after the event's id. The cache creates, reads and deletes those
        /// files and no others, so the directory may hold other things; it
        /// is still best given a directory of its own.
        case disk(directory: URL, maxSize: Int64)
    }
    
    /// Statistics about the cache
    public struct Statistics: Sendable {
        public let totalEvents: Int
        public let memoryEvents: Int
        public let diskEvents: Int
        public let cacheHits: Int
        public let cacheMisses: Int
        public let diskSize: Int64
        public let oldestEventDate: Date?
        public let newestEventDate: Date?
    }
    
    // MARK: - Properties
    
    private let configuration: Configuration
    
    /// The events held in memory.
    private var memoryCache: [String: CachedEvent] = [:]
    
    /// Which of the events in memory was used longest ago.
    private var accessLog = AccessLog()
    
    /// What is known of every event the cache holds, in memory or on disk,
    /// by event id.
    private var indexEntries: [String: IndexEntry] = [:]
    
    /// Event indices for efficient querying
    private var authorIndex: [String: Set<String>] = [:] // author -> event IDs
    private var kindIndex: [Int: Set<String>] = [:] // kind -> event IDs
    private var tagIndex: [TagKey: Set<String>] = [:] // single-letter tag -> event IDs
    
    /// Disk storage
    private let diskStorage: DiskEventStorage?
    
    /// The indexing of what was on disk when the cache was created. It is
    /// done once, the first time something asks a question only the indices
    /// can answer.
    private var diskIndexing: Task<Void, Never>?
    
    /// Counts the times the cache has been cleared, so that an indexing of
    /// the disk that was under way when it was does not bring back what was
    /// cleared.
    private var clearCount = 0
    
    /// Cache statistics
    private var stats = CacheStats()
    
    /// Cleanup timer
    private var cleanupTask: Task<Void, Never>?
    
    // MARK: - Initialization
    
    /// Creates a new event cache with the specified configuration
    public init(configuration: Configuration = .memory()) {
        self.configuration = configuration
        
        // Initialize disk storage if needed
        switch configuration.persistence {
        case .memory:
            self.diskStorage = nil
        case .disk(let directory, let maxSize):
            self.diskStorage = DiskEventStorage(directory: directory, maxSize: maxSize)
        }
    }
    
    deinit {
        cleanupTask?.cancel()
        diskIndexing?.cancel()
    }
    
    // MARK: - Event Storage
    
    /// Stores an event in the cache
    ///
    /// Only an authentic event is stored: one whose id is the hash of its
    /// contents and whose signature is its author's. How old the event is
    /// makes no difference.
    ///
    /// - Parameter event: The event to store
    /// - Returns: Whether the event was newly stored (false if it was already cached)
    /// - Throws: `NostrError` if the event is not authentic, or an error from
    ///   the file system if it could not be written to disk
    @discardableResult
    public func store(_ event: NostrEvent) async throws -> Bool {
        let eventId = event.id
        
        // Check if already cached
        if await cachedEvent(id: eventId) != nil {
            stats.cacheHits += 1
            return false
        }
        
        stats.cacheMisses += 1
        
        // Validate event
        guard try KeyPair.verifyEvent(event) else {
            throw NostrError.invalidEvent(reason: .invalidContent)
        }
        
        // Looking on disk suspended this call, and another may have stored
        // the event in the meantime.
        guard memoryCache[eventId] == nil else { return false }
        
        // Create cached event
        let cachedEvent = CachedEvent(
            event: event,
            receivedAt: Date(),
            relays: []
        )
        
        // Add to memory cache and update indices
        addToMemoryCache(cachedEvent)
        index(event)
        startCleanupTaskIfNeeded()
        
        // Add to disk storage if configured
        if let diskStorage = diskStorage {
            try await diskStorage.store(cachedEvent)
        }
        
        return true
    }
    
    /// Stores multiple events efficiently
    /// - Parameter events: Array of events to store
    /// - Returns: Number of newly stored events
    @discardableResult
    public func storeMany(_ events: [NostrEvent]) async throws -> Int {
        var newEvents = 0
        
        for event in events {
            if try await store(event) {
                newEvents += 1
            }
        }
        
        return newEvents
    }
    
    // MARK: - Event Retrieval
    
    /// Retrieves an event by ID
    /// - Parameter id: The event ID
    /// - Returns: The event if found
    public func event(id: EventID) async -> NostrEvent? {
        guard let cached = await cachedEvent(id: id) else {
            stats.cacheMisses += 1
            return nil
        }
        
        stats.cacheHits += 1
        return cached.event
    }
    
    /// The cached event with an id, from memory or, failing that, from disk.
    private func cachedEvent(id: String) async -> CachedEvent? {
        // Check memory cache
        if let cached = memoryCache[id] {
            accessLog.touch(id)
            return cached
        }
        
        // Check disk storage
        guard let cached = await diskStorage?.load(eventId: id) else { return nil }
        
        addToMemoryCache(cached)
        index(cached.event)
        return cached
    }
    
    /// Queries events matching a filter
    ///
    /// Events come back newest first and, between events of the same second,
    /// lowest id first, as relays order them. `search` is matched against
    /// the content, ignoring case.
    ///
    /// - Parameter filter: The filter to match events against
    /// - Returns: Array of matching events
    public func query(filter: Filter) async -> [NostrEvent] {
        await indexDiskIfNeeded()
        
        // Narrow down by what the indices know, then by time, before a
        // single event is loaded: with a limit, only about that many are.
        let since = filter.since ?? .min
        let until = filter.until ?? .max
        var candidates: [(id: String, createdAt: Int64)] = []
        for id in candidateIDs(for: filter) {
            guard let createdAt = indexEntries[id]?.createdAt, createdAt >= since, createdAt <= until else { continue }
            candidates.append((id, createdAt))
        }
        candidates.sort { first, second in
            first.createdAt == second.createdAt ? first.id < second.id : first.createdAt > second.createdAt
        }
        
        let limit = filter.limit.flatMap { $0 > 0 ? $0 : nil }
        var events: [NostrEvent] = []
        
        for candidate in candidates {
            if let limit, events.count >= limit { break }
            
            guard let cached = await cachedEvent(id: candidate.id) else {
                // Gone from disk behind the cache's back.
                unindex(candidate.id)
                continue
            }
            if matchesFilter(event: cached.event, filter: filter) {
                events.append(cached.event)
            }
        }
        
        stats.cacheHits += events.count
        return events
    }
    
    /// Gets events by author
    /// - Parameters:
    ///   - author: The author's public key
    ///   - kinds: Optional event kinds to filter by
    ///   - limit: Maximum number of events to return
    /// - Returns: Array of events from the author
    public func eventsByAuthor(
        _ author: PublicKey,
        kinds: [EventKind]? = nil,
        limit: Int? = nil
    ) async -> [NostrEvent] {
        var filter = Filter(authors: [author])
        filter.kinds = kinds?.map { $0.rawValue }
        filter.limit = limit
        
        return await query(filter: filter)
    }
    
    // MARK: - Event Deletion
    
    /// Removes an event from the cache
    /// - Parameter id: The event ID to remove
    /// - Returns: Whether an event was removed
    @discardableResult
    public func remove(id: EventID) async -> Bool {
        let wasInMemory = memoryCache.removeValue(forKey: id) != nil
        accessLog.remove(id)
        unindex(id)
        
        let wasOnDisk = await diskStorage?.delete(eventId: id) ?? false
        return wasInMemory || wasOnDisk
    }
    
    /// Processes event deletions according to NIP-09
    ///
    /// Only an author can delete their own events, so the request has to be
    /// authentic: one whose id or signature does not verify is ignored.
    ///
    /// - Parameter deletionEvent: The deletion event (kind 5)
    public func processDeletion(_ deletionEvent: NostrEvent) async {
        guard deletionEvent.kind == EventKind.deletion.rawValue,
              (try? KeyPair.verifyEvent(deletionEvent)) == true else { return }
        
        // Get event IDs to delete
        let eventIds = deletionEvent.tags
            .filter { $0.first == "e" && $0.count >= 2 }
            .map { $0[1] }
        
        // Only delete events from the same author
        for eventId in eventIds {
            if let cached = await cachedEvent(id: eventId),
               cached.event.pubkey == deletionEvent.pubkey {
                await remove(id: eventId)
            }
        }
    }
    
    // MARK: - Cache Management
    
    /// Clears all events from the cache
    ///
    /// On disk, the files of cached events are removed. Anything else in the
    /// cache's directory is left as it is.
    public func clear() async {
        diskIndexing?.cancel()
        // Nothing is left on disk to index.
        diskIndexing = Task {}
        clearCount += 1
        
        memoryCache.removeAll()
        accessLog = AccessLog()
        indexEntries.removeAll()
        authorIndex.removeAll()
        kindIndex.removeAll()
        tagIndex.removeAll()
        
        await diskStorage?.clear()
        
        stats = CacheStats()
    }
    
    /// Gets current cache statistics
    public func statistics() async -> Statistics {
        await indexDiskIfNeeded()
        
        let diskEvents = await diskStorage?.count() ?? 0
        let diskSize = await diskStorage?.size() ?? 0
        let timestamps = indexEntries.values.map(\.createdAt)
        
        return Statistics(
            // Every event the cache holds, counted once wherever it is kept.
            totalEvents: indexEntries.count,
            memoryEvents: memoryCache.count,
            diskEvents: diskEvents,
            cacheHits: stats.cacheHits,
            cacheMisses: stats.cacheMisses,
            diskSize: diskSize,
            oldestEventDate: timestamps.min().map { Date(timeIntervalSince1970: TimeInterval($0)) },
            newestEventDate: timestamps.max().map { Date(timeIntervalSince1970: TimeInterval($0)) }
        )
    }
    
    /// Drops the events that have been in the cache for longer than
    /// ``Configuration/maxEventAge``, and on disk as many of the oldest as
    /// it takes to get back under the size limit.
    ///
    /// Runs every ``Configuration/cleanupInterval`` if
    /// ``Configuration/autoCleanup`` is on; `internal` so that tests need not
    /// wait for it.
    func performCleanup() async {
        let cutoffDate = Date().addingTimeInterval(-configuration.maxEventAge)
        
        // Find expired events
        let expiredIds = memoryCache.values
            .filter { $0.receivedAt < cutoffDate }
            .map(\.event.id)
        
        // Remove expired events
        for eventId in expiredIds {
            await remove(id: eventId)
        }
        
        // Clean up disk storage, and forget what it dropped
        for eventId in await diskStorage?.cleanup(removingEventsStoredBefore: cutoffDate) ?? [] {
            memoryCache.removeValue(forKey: eventId)
            accessLog.remove(eventId)
            unindex(eventId)
        }
    }
    
    // MARK: - Private Methods
    
    /// The ids of the events that can match `filter`, going by the indices.
    private func candidateIDs(for filter: Filter) -> Set<String> {
        var candidateSets: [Set<String>] = []
        
        // Filter by IDs
        if let ids = filter.ids {
            candidateSets.append(Set(ids))
        }
        
        // Filter by authors
        if let authors = filter.authors {
            candidateSets.append(authors.reduce(into: Set<String>()) { $0.formUnion(authorIndex[$1] ?? []) })
        }
        
        // Filter by kinds
        if let kinds = filter.kinds {
            candidateSets.append(kinds.reduce(into: Set<String>()) { $0.formUnion(kindIndex[$1] ?? []) })
        }
        
        // Filter by e and p tags. A tag no cached event carries leaves
        // nothing to match, which is not the same as no condition at all.
        for (name, values) in [("e", filter.e), ("p", filter.p)] {
            guard let values else { continue }
            candidateSets.append(values.reduce(into: Set<String>()) {
                $0.formUnion(tagIndex[TagKey(name: name, value: $1)] ?? [])
            })
        }
        
        // Intersect all candidate sets, the smallest first
        candidateSets.sort { $0.count < $1.count }
        guard let smallest = candidateSets.first else {
            // No condition the indices can help with: every event.
            return Set(indexEntries.keys)
        }
        return candidateSets.dropFirst().reduce(smallest) { $0.intersection($1) }
    }
    
    private func matchesFilter(event: NostrEvent, filter: Filter) -> Bool {
        // Check IDs
        if let ids = filter.ids, !ids.contains(event.id) {
            return false
        }
        
        // Check authors
        if let authors = filter.authors, !authors.contains(event.pubkey) {
            return false
        }
        
        // Check kinds
        if let kinds = filter.kinds, !kinds.contains(event.kind) {
            return false
        }
        
        // Check time range
        if let since = filter.since, event.createdAt < since {
            return false
        }
        if let until = filter.until, event.createdAt > until {
            return false
        }
        
        // Check e tags
        if let eTags = filter.e {
            let eventETags = event.tags.filter { $0.count >= 2 && $0[0] == "e" }.map { $0[1] }
            if !eTags.contains(where: { eventETags.contains($0) }) {
                return false
            }
        }
        
        // Check p tags
        if let pTags = filter.p {
            let eventPTags = event.tags.filter { $0.count >= 2 && $0[0] == "p" }.map { $0[1] }
            if !pTags.contains(where: { eventPTags.contains($0) }) {
                return false
            }
        }
        
        // Check search terms
        if let search = filter.search, !search.isEmpty,
           !event.content.localizedCaseInsensitiveContains(search) {
            return false
        }
        
        return true
    }
    
    private func addToMemoryCache(_ cached: CachedEvent) {
        let eventId = cached.event.id
        
        memoryCache[eventId] = cached
        accessLog.touch(eventId)
        
        // Check memory limit
        while memoryCache.count > max(0, configuration.maxMemoryEvents),
              let oldestId = accessLog.removeLeastRecentlyUsed() {
            memoryCache.removeValue(forKey: oldestId)
            
            // An event that is also on disk is still in the cache, and is
            // found and read back when asked for. One that was only in
            // memory is gone.
            if diskStorage == nil {
                unindex(oldestId)
            }
        }
    }
    
    /// Makes an event findable by its author, kind and tags.
    private func index(_ event: NostrEvent) {
        let eventId = event.id
        guard indexEntries[eventId] == nil else { return }
        
        let entry = IndexEntry(event)
        indexEntries[eventId] = entry
        authorIndex[entry.pubkey, default: []].insert(eventId)
        kindIndex[entry.kind, default: []].insert(eventId)
        for tag in entry.tags {
            tagIndex[tag, default: []].insert(eventId)
        }
    }
    
    /// Forgets where an event was to be found.
    private func unindex(_ eventId: String) {
        guard let entry = indexEntries.removeValue(forKey: eventId) else { return }
        
        authorIndex[entry.pubkey]?.remove(eventId)
        if authorIndex[entry.pubkey]?.isEmpty == true {
            authorIndex.removeValue(forKey: entry.pubkey)
        }
        
        kindIndex[entry.kind]?.remove(eventId)
        if kindIndex[entry.kind]?.isEmpty == true {
            kindIndex.removeValue(forKey: entry.kind)
        }
        
        for tag in entry.tags {
            tagIndex[tag]?.remove(eventId)
            if tagIndex[tag]?.isEmpty == true {
                tagIndex.removeValue(forKey: tag)
            }
        }
    }
    
    /// Indexes the events that were on disk when the cache was created, the
    /// first time it is called, and waits for that to be done every time.
    ///
    /// The indices live in memory and start out empty, while the events on
    /// disk outlast the app. Without this, a cache that was full when the
    /// app last quit could find none of it by author, kind or tag.
    private func indexDiskIfNeeded() async {
        if diskIndexing == nil, let diskStorage {
            let clearCount = clearCount
            diskIndexing = Task { [weak self] in
                // A batch at a time, so that a large cache is never all in
                // memory at once.
                for batch in await diskStorage.eventIDs().chunked(into: 500) {
                    guard !Task.isCancelled else { return }
                    let events = await diskStorage.events(withIDs: batch)
                    await self?.index(events, readBeforeClear: clearCount)
                }
            }
        }
        await diskIndexing?.value
    }
    
    /// Indexes events read from disk, unless the cache has been cleared
    /// since the reading began.
    private func index(_ events: [NostrEvent], readBeforeClear clearCount: Int) {
        guard clearCount == self.clearCount else { return }
        for event in events {
            index(event)
        }
    }
    
    private func startCleanupTaskIfNeeded() {
        // An interval that is not a positive length of time would be no
        // pause at all between one cleanup and the next.
        guard configuration.autoCleanup, cleanupTask == nil, configuration.cleanupInterval > 0 else { return }
        let interval = Duration.wait(seconds: configuration.cleanupInterval)
        
        cleanupTask = Task { [weak self] in
            while (try? await Task.sleep(for: interval)) != nil {
                guard let self else { return }
                await self.performCleanup()
            }
        }
    }
}

// MARK: - Supporting Types

/// A cached event with metadata
private struct CachedEvent: Sendable {
    let event: NostrEvent
    let receivedAt: Date
    var relays: Set<String>
}

/// Cache statistics
private struct CacheStats {
    var cacheHits: Int = 0
    var cacheMisses: Int = 0
}

/// A tag an event can be found by: its name and first value.
private struct TagKey: Hashable {
    let name: String
    let value: String
}

/// What the cache keeps in memory about every event it holds, wherever the
/// event itself is: enough to find it by, to order it by, and to take it out
/// of the indices again.
private struct IndexEntry {
    let pubkey: PublicKey
    let kind: Int
    let createdAt: Int64
    let tags: [TagKey]
    
    init(_ event: NostrEvent) {
        pubkey = event.pubkey
        kind = event.kind
        createdAt = event.createdAt
        // Single-letter tags are the ones filters can ask for (NIP-01). The
        // others — the invoice in a zap receipt, say — can be long, and
        // nothing would ever look them up.
        tags = event.tags.compactMap { tag in
            guard tag.count >= 2, tag[0].count == 1 else { return nil }
            return TagKey(name: tag[0], value: tag[1])
        }
    }
}

/// Keeps track of which of a set of ids was used least recently.
///
/// Every use is appended to a log. An id's earlier entries are not searched
/// for and removed, which would cost a pass over the log on every use: they
/// are left where they are and recognised as out of date when they come to
/// the front. The log is rewritten without them once they outnumber the
/// entries that count.
private struct AccessLog {
    private var entries: [(id: String, tick: UInt64)] = []
    private var head = 0
    private var latestTick: [String: UInt64] = [:]
    private var tick: UInt64 = 0
    
    /// Records that `id` was used just now.
    mutating func touch(_ id: String) {
        tick += 1
        latestTick[id] = tick
        entries.append((id, tick))
        
        if entries.count - head > 2 * latestTick.count + 64 {
            entries = entries[head...].filter { latestTick[$0.id] == $0.tick }
            head = 0
        }
    }
    
    /// Stops keeping track of `id`.
    mutating func remove(_ id: String) {
        latestTick.removeValue(forKey: id)
    }
    
    /// Stops keeping track of the id used longest ago, and returns it.
    mutating func removeLeastRecentlyUsed() -> String? {
        while head < entries.count {
            let entry = entries[head]
            head += 1
            if latestTick[entry.id] == entry.tick {
                latestTick.removeValue(forKey: entry.id)
                return entry.id
            }
        }
        return nil
    }
}

private extension Array {
    /// The array cut into consecutive pieces of `size` elements, the last
    /// one possibly shorter.
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: Swift.max(1, size)).map { start in
            Array(self[start..<Swift.min(start + Swift.max(1, size), count)])
        }
    }
}

// MARK: - Disk Storage

/// Handles disk persistence for events
///
/// Each event is a file named after its id. Those are the only files this
/// creates, reads or deletes: the directory is given by the app, and what
/// else it holds is not the cache's to touch.
private actor DiskEventStorage {
    private let directory: URL
    private let maxSize: Int64
    private let fileManager = FileManager.default
    
    init(directory: URL, maxSize: Int64) {
        self.directory = directory
        self.maxSize = maxSize
        
        // Create directory if needed
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    
    // MARK: Files
    
    /// Whether `id` is an event id as it is written: 64 lowercase hex digits.
    private static func isEventID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
    
    /// The file of the event with an id, or `nil` if `id` is not an event
    /// id. Ids come from callers and from relays, and one such as
    /// `../../Documents/notes` would otherwise name a file that is none of
    /// the cache's business.
    private func fileURL(for eventId: String) -> URL? {
        guard Self.isEventID(eventId) else { return nil }
        return directory.appendingPathComponent("\(eventId).json")
    }
    
    /// The event files in the directory.
    private func eventFiles(includingPropertiesForKeys keys: [URLResourceKey] = []) -> [URL] {
        let contents = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return contents.filter { url in
            url.pathExtension == "json" && Self.isEventID(url.deletingPathExtension().lastPathComponent)
        }
    }
    
    // MARK: Events
    
    func store(_ cached: CachedEvent) throws {
        guard let fileURL = fileURL(for: cached.event.id) else {
            throw NostrError.invalidEvent(reason: .missingId)
        }
        
        let data = try JSONEncoder().encode(cached.event)
        try data.write(to: fileURL, options: .atomic)
    }
    
    /// The cached event with an id, or `nil` if there is no file for it or
    /// the file cannot be read as an event.
    func load(eventId: String) -> CachedEvent? {
        guard let fileURL = fileURL(for: eventId),
              let data = try? Data(contentsOf: fileURL),
              let event = try? JSONDecoder().decode(NostrEvent.self, from: data),
              event.id == eventId else {
            return nil
        }
        
        return CachedEvent(
            event: event,
            receivedAt: Self.storageDate(of: fileURL),
            relays: []
        )
    }
    
    /// When a file was written: its creation date, or failing that the date
    /// it was last changed. A file that can tell neither counts as new, so
    /// that it is not taken for expired.
    private static func storageDate(of url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? Date()
    }
    
    /// The events with the given ids that are on disk and readable.
    func events(withIDs ids: [String]) -> [NostrEvent] {
        ids.compactMap { load(eventId: $0)?.event }
    }
    
    /// - Returns: Whether there was a file to delete.
    @discardableResult
    func delete(eventId: String) -> Bool {
        guard let fileURL = fileURL(for: eventId) else { return false }
        return (try? fileManager.removeItem(at: fileURL)) != nil
    }
    
    func eventIDs() -> [String] {
        eventFiles().map { $0.deletingPathExtension().lastPathComponent }
    }
    
    func count() -> Int {
        eventFiles().count
    }
    
    func size() -> Int64 {
        eventFiles(includingPropertiesForKeys: [.fileSizeKey]).reduce(0) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }
    
    func clear() {
        for url in eventFiles() {
            try? fileManager.removeItem(at: url)
        }
    }
    
    /// Deletes the events stored before `cutoffDate`, and then the oldest of
    /// the rest until what is left fits the size limit.
    ///
    /// - Returns: The ids of the events that were deleted.
    func cleanup(removingEventsStoredBefore cutoffDate: Date) -> [String] {
        let files = eventFiles(includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
            .map { url -> (url: URL, storedAt: Date, size: Int64) in
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return (url, Self.storageDate(of: url), Int64(size))
            }
            .sorted { $0.storedAt < $1.storedAt }
        
        var excess = files.reduce(0) { $0 + $1.size } - maxSize
        var removed: [String] = []
        
        // Oldest first: expired ones, and then as many more as are in the
        // way of the size limit.
        for file in files where file.storedAt < cutoffDate || excess > 0 {
            guard (try? fileManager.removeItem(at: file.url)) != nil else { continue }
            excess -= file.size
            removed.append(file.url.deletingPathExtension().lastPathComponent)
        }
        
        return removed
    }
}
