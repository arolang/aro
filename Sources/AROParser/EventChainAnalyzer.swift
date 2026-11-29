// ============================================================
// EventChainAnalyzer.swift
// ARO Parser - Circular Event Chain Detection
// ============================================================

import Foundation

// MARK: - Event Cycle

/// Represents a detected circular event chain
public struct EventCycle: Sendable, Equatable {
    /// The event types forming the cycle (e.g., ["UserCreated", "FileCreated", "UserCreated"])
    public let events: [String]

    /// The feature set names involved in the cycle
    public let featureSets: [String]

    /// Location of the first handler in the cycle (for error reporting)
    public let location: SourceLocation?

    /// Whether some link of the cycle is emitted only under a `when`
    /// condition (GitLab #948). Such a cycle can stop — a round loop that
    /// ends after N rounds is the usual shape — so it is a warning rather
    /// than an error. An unguarded cycle cannot stop and stays an error.
    public let isGuarded: Bool

    public init(
        events: [String], featureSets: [String], location: SourceLocation?,
        isGuarded: Bool = false
    ) {
        self.events = events
        self.featureSets = featureSets
        self.location = location
        self.isGuarded = isGuarded
    }

    /// Returns a human-readable description of the cycle
    public var description: String {
        events.joined(separator: " → ")
    }
}

// MARK: - Handler Info

/// Information about an event handler
struct HandlerInfo {
    let featureSetName: String
    let handledEventType: String
    let emittedEventTypes: Set<String>
    /// The subset of `emittedEventTypes` whose every emission is guarded by
    /// a `when` condition (GitLab #948).
    let guardedEventTypes: Set<String>
    let location: SourceLocation
}

// MARK: - Event Chain Analyzer

/// Analyzes event flow graphs to detect circular chains
public final class EventChainAnalyzer: Sendable {

    /// System handler patterns that are excluded from cycle detection.
    /// Injected at init so new handler types don't require modifying this class.
    public let excludedHandlerPatterns: Set<String>

    public init(excludedHandlerPatterns: Set<String> = ["Socket Event Handler", "File Event Handler"]) {
        self.excludedHandlerPatterns = excludedHandlerPatterns
    }

    // MARK: - Public Interface

    /// Resolved event-flow graph plus the side-maps cycle
    /// detection (and other analyses) need.
    public struct EventGraph: Sendable {
        /// Every edge: handled event → event its handler emits or delivers.
        public let graph: [String: Set<String>]
        /// The edges every one of whose emissions sits under a `when`
        /// condition, so the handler may not take them (GitLab #948). A
        /// subset of `graph`.
        public let guardedEdges: [String: Set<String>]
        public let handlerLocations: [String: SourceLocation]
        public let eventToHandler: [String: String]

        public init(
            graph: [String: Set<String>],
            guardedEdges: [String: Set<String>] = [:],
            handlerLocations: [String: SourceLocation],
            eventToHandler: [String: String]
        ) {
            self.graph = graph
            self.guardedEdges = guardedEdges
            self.handlerLocations = handlerLocations
            self.eventToHandler = eventToHandler
        }

        /// The edges taken whatever the conditions say.
        var unguardedGraph: [String: Set<String>] {
            graph.reduce(into: [:]) { result, entry in
                result[entry.key] = entry.value.subtracting(guardedEdges[entry.key] ?? [])
            }
        }
    }

    /// Build the event-flow graph from a set of analyzed feature
    /// sets. Exposed publicly so callers running multiple analyses
    /// over the same input (cycle detection, fan-in inspection, …)
    /// can pay the graph-construction cost once and reuse the
    /// result (#346).
    public func buildEventGraph(
        in featureSets: [AnalyzedFeatureSet]
    ) -> EventGraph {
        let handlers = extractHandlers(from: featureSets)

        var graph: [String: Set<String>] = [:]
        // Edges seen at least once without a guard. Several handlers may
        // handle one event; an edge is guarded only if no handler takes it
        // unconditionally.
        var unguarded: [String: Set<String>] = [:]
        var handlerLocations: [String: SourceLocation] = [:]
        var eventToHandler: [String: String] = [:]

        for handler in handlers {
            let handled = handler.handledEventType
            handlerLocations[handled] = handler.location
            eventToHandler[handled] = handler.featureSetName

            for emitted in handler.emittedEventTypes {
                graph[handled, default: []].insert(emitted)
                if !handler.guardedEventTypes.contains(emitted) {
                    unguarded[handled, default: []].insert(emitted)
                }
            }
        }

        var guardedEdges: [String: Set<String>] = [:]
        for (from, targets) in graph {
            let guarded = targets.subtracting(unguarded[from] ?? [])
            if !guarded.isEmpty { guardedEdges[from] = guarded }
        }

        return EventGraph(
            graph: graph,
            guardedEdges: guardedEdges,
            handlerLocations: handlerLocations,
            eventToHandler: eventToHandler
        )
    }

    /// Detects circular event chains in the given feature sets.
    /// Convenience wrapper that builds the graph then runs DFS.
    public func detectCycles(in featureSets: [AnalyzedFeatureSet]) -> [EventCycle] {
        detectCycles(in: buildEventGraph(in: featureSets))
    }

    /// Detects circular event chains using a previously-built
    /// graph. Use when running multiple analyses over the same
    /// feature-set input.
    ///
    /// Two passes (GitLab #948). The first runs over the edges taken
    /// unconditionally, and every cycle it finds is unguarded — an error. The
    /// second runs over every edge and keeps only the cycles that use at
    /// least one guarded edge, reported as guarded. One pass would let a
    /// guarded cycle hide an unguarded one: the DFS reports one cycle per
    /// back edge, and the one it happens to find first through a shared
    /// node could be the bounded one.
    public func detectCycles(in graph: EventGraph) -> [EventCycle] {
        let unguarded = detectCyclesInGraph(
            graph.unguardedGraph,
            handlerLocations: graph.handlerLocations,
            eventToHandler: graph.eventToHandler,
            isGuarded: false
        )
        guard !graph.guardedEdges.isEmpty else { return unguarded }

        // Not a second coloured DFS: that finds one cycle per back edge, and
        // which one depends on the order it meets a shared node's neighbours.
        // Entering A → C → B first blackens B, so the guarded A → B → A behind
        // it was never seen. That order is Set iteration order, randomised
        // per process, so the warning came and went between runs. Instead, a
        // guarded edge u → v closes a cycle exactly when v reaches u, and the
        // shortest such path is that cycle.
        var seen = Set(unguarded.map { Self.canonical($0.events) })
        var guarded: [EventCycle] = []
        for from in graph.guardedEdges.keys.sorted() {
            for to in (graph.guardedEdges[from] ?? []).sorted() {
                guard let back = Self.shortestPath(from: to, to: from, in: graph.graph) else {
                    continue
                }
                let events = [from] + back
                guard seen.insert(Self.canonical(events)).inserted else { continue }
                guarded.append(EventCycle(
                    events: events,
                    featureSets: events.dropLast().compactMap { graph.eventToHandler[$0] },
                    location: graph.handlerLocations[from],
                    isGuarded: true
                ))
            }
        }
        return unguarded + guarded
    }

    /// The shortest path `start` … `goal` (both included), breadth first with
    /// sorted neighbours, so the same graph always yields the same path.
    /// `start == goal` is the zero-length path: a self-loop's return leg.
    private static func shortestPath(
        from start: String, to goal: String, in graph: [String: Set<String>]
    ) -> [String]? {
        if start == goal { return [start] }
        var previous: [String: String] = [start: start]
        var queue = [start]
        var index = 0
        while index < queue.count {
            let node = queue[index]
            index += 1
            for next in (graph[node] ?? []).sorted() where previous[next] == nil {
                previous[next] = node
                if next == goal {
                    var path = [goal]
                    var cursor = goal
                    while cursor != start {
                        cursor = previous[cursor]!
                        path.append(cursor)
                    }
                    return path.reversed()
                }
                queue.append(next)
            }
        }
        return nil
    }

    /// One spelling per cycle, whichever node the DFS entered it from.
    private static func canonical(_ events: [String]) -> String {
        events.dropLast().sorted().joined(separator: ",")
    }

    // MARK: - Handler Extraction

    /// Extracts handler information from feature sets
    private func extractHandlers(from featureSets: [AnalyzedFeatureSet]) -> [HandlerInfo] {
        var handlers: [HandlerInfo] = []

        for analyzed in featureSets {
            let featureSet = analyzed.featureSet

            // Check if this is a domain event handler
            guard let eventType = extractHandledEventType(from: featureSet.businessActivity) else {
                continue
            }

            // Find all Emit / Deliver statements in this handler
            let emissions = findEmittedEvents(in: featureSet.statements)

            handlers.append(HandlerInfo(
                featureSetName: featureSet.name,
                handledEventType: eventType,
                emittedEventTypes: emissions.all,
                guardedEventTypes: emissions.guardedOnly,
                location: featureSet.span.start
            ))
        }

        return handlers
    }

    /// Extracts the handled event type from a business activity
    /// - Parameter activity: The business activity string (e.g., "UserCreated Handler")
    /// - Returns: The event type if this is a domain handler, nil otherwise
    private func extractHandledEventType(from activity: String) -> String? {
        // A `dedupe:` handler is exempt, because dedupe is precisely what ends
        // the chain: `Handler<dedupe:url>` runs once per distinct `url`, so a
        // crawler that emits `CrawlPage` from its own `CrawlPage` handler
        // terminates when the frontier does (ARO-0007 §3.6, and the crawler in
        // its §3.6 example is the canonical shape).
        //
        // It used to be exempt by accident: `extractEventType` required the
        // activity to *end* in " Handler", which `CrawlPage Handler<dedupe:url>`
        // does not, so the handler was invisible to cycle detection — and to
        // everything else that asked the same question. Unifying the
        // classifiers (GitLab #724) made it visible and turned a documented,
        // terminating pattern into "Circular event chain detected". Exempt it
        // on purpose instead.
        guard !declaresDedupe(activity) else { return nil }
        return EventAnalyzer.extractEventType(from: activity)
    }

    /// Whether a business activity carries a `dedupe:` declaration in its
    /// state-guard segment — `Handler<dedupe:url>`, or combined with a guard
    /// as `Handler<status:new;dedupe:url>`.
    private func declaresDedupe(_ activity: String) -> Bool {
        guard let open = activity.firstIndex(of: "<"),
              let close = activity.lastIndex(of: ">"), open < close else { return false }
        return activity[activity.index(after: open)..<close]
            .split(separator: ";")
            .contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("dedupe:") }
    }

    /// Finds all event types emitted by the given statements
    ///
    /// GitLab #723: `AROStatementWalk` decides where an `Emit` can be
    /// written. The private visitor this replaces entered `when` blocks,
    /// match arms and for-each bodies but not while loops, range loops or
    /// pipelines, so an event emitted there was absent from the chain graph —
    /// the cycle it closed was not reported, and the handler it fed looked
    /// unreachable.
    ///
    /// GitLab #948: `Deliver` publishes the same event as `Emit` and only
    /// waits for the handlers, so it closes a cycle exactly as `Emit` does.
    /// It used to be invisible here, so a cycle the checker rejected with
    /// `Emit` was accepted when written with `Deliver`.
    ///
    /// An emission is *guarded* when a `when` condition decides whether it
    /// runs: a guard on the statement itself, or an enclosing `when { … }`
    /// block. Loop bodies, match arms and pipelines are not counted — a
    /// `for each` over a non-empty list emits unconditionally.
    ///
    /// - Parameter statements: The statements to search
    /// - Returns: Every event type emitted or delivered, and the subset whose
    ///   every emission is guarded
    private func findEmittedEvents(
        in statements: [Statement]
    ) -> (all: Set<String>, guardedOnly: Set<String>) {
        // Statements inside a `when { … }` block, by source offset. The walk
        // is the shared one; this only records which of its statements a
        // block encloses.
        var insideWhenBlock: Set<Int> = []
        for case let block as WhenStatement in AROStatementWalk.flattenAll(statements) {
            for inner in AROStatementWalk.flatten(block.body) {
                insideWhenBlock.insert(inner.span.start.offset)
            }
        }

        var all: Set<String> = []
        var unguarded: Set<String> = []
        for statement in AROStatementWalk.flatten(statements)
        where Self.publishingVerbs.contains(statement.action.verb.lowercased()) {
            // The event type is in the result's base
            // (e.g., "UserCreated" from <UserCreated: event>).
            let event = statement.result.base
            all.insert(event)
            let guarded = statement.statementGuard.isPresent
                || insideWhenBlock.contains(statement.span.start.offset)
            if !guarded { unguarded.insert(event) }
        }
        return (all, all.subtracting(unguarded))
    }

    /// The verbs that hand a domain event to its handlers.
    static let publishingVerbs: Set<String> = ["emit", "deliver"]

    // MARK: - Cycle Detection

    /// DFS node colors for cycle detection
    private enum Color {
        case white  // Unvisited
        case gray   // In current path (visiting)
        case black  // Fully processed
    }

    /// Detects cycles in the event flow graph using DFS
    private func detectCyclesInGraph(
        _ graph: [String: Set<String>],
        handlerLocations: [String: SourceLocation],
        eventToHandler: [String: String],
        isGuarded: Bool
    ) -> [EventCycle] {
        var colors: [String: Color] = [:]
        var path: [String] = []
        var cycles: [EventCycle] = []
        var foundCycles: Set<String> = []  // To avoid duplicate cycles

        func dfs(_ node: String) {
            colors[node] = .gray
            path.append(node)

            for neighbor in (graph[node] ?? []).sorted() {
                if colors[neighbor] == .gray {
                    // Found cycle - extract it from path
                    if let startIndex = path.firstIndex(of: neighbor) {
                        let cycleEvents = Array(path[startIndex...]) + [neighbor]

                        // Create a canonical representation to detect duplicates
                        let canonical = Self.canonical(cycleEvents)
                        if !foundCycles.contains(canonical) {
                            foundCycles.insert(canonical)

                            // Build list of feature sets involved
                            let featureSetNames = cycleEvents.dropLast().compactMap { eventToHandler[$0] }

                            // Get location of first handler in cycle
                            let location = handlerLocations[neighbor]

                            cycles.append(EventCycle(
                                events: cycleEvents,
                                featureSets: featureSetNames,
                                location: location,
                                isGuarded: isGuarded
                            ))
                        }
                    }
                } else if colors[neighbor] == nil || colors[neighbor] == .white {
                    dfs(neighbor)
                }
            }

            path.removeLast()
            colors[node] = .black
        }

        // Run DFS from all nodes
        for node in graph.keys.sorted() {
            if colors[node] != .black {
                dfs(node)
            }
        }

        return cycles
    }
}
