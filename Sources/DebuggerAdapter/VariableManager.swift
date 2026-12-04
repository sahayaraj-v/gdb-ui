import Foundation
import DebuggerCore

/// Adapter-owned variable inspector coordinator handling:
/// - Scoped stable IDs (`t<thread>:f<frame>:<name>` + driver varobj handles),
/// - Preservation of user-expanded tree paths across step/continue stops,
/// - Per-node diff detection (`isChanged` and `changedIDs`) cleanly separated for locals & watches,
/// - Explicit cleanup (`releaseVariableHandles`) so drivers like GDB/MI don't leak varobjs.
public actor VariableManager {
    private var locals: [VariableNode] = []
    private var watches: [VariableNode] = []
    private var watchExpressions: [String] = []
    private var activeWatchDriverIDs: [String: String] = [:] // expr -> driver handle ID

    private var expandedIDs: Set<String> = []
    private var expandedPaths: Set<String> = [] // stable expression/name path surviving handle re-creation
    private var previousValuesByScopeKey: [String: String] = [:]
    private var lastScopeKey: String?

    public init() {}

    public func currentSnapshot() -> (locals: [VariableNode], watches: [VariableNode], changedIDs: Set<String>) {
        (locals, watches, collectChangedIDs(locals + watches))
    }

    public func reset() {
        locals.removeAll()
        watches.removeAll()
        watchExpressions.removeAll()
        activeWatchDriverIDs.removeAll()
        expandedIDs.removeAll()
        expandedPaths.removeAll()
        previousValuesByScopeKey.removeAll()
        lastScopeKey = nil
    }

    /// Refreshes locals and re-evaluates all watch expressions for the given thread/frame,
    /// preserving any expanded children and computing per-node diffs.
    public func refreshAll(
        threadID: String?,
        frameIndex: Int,
        using driver: any DebuggerDriver
    ) async -> (locals: [VariableNode], watches: [VariableNode], changedIDs: Set<String>) {
        let scopeKey = "\(threadID ?? "active"):\(frameIndex)"
        let isSameScope = (lastScopeKey == scopeKey)
        let oldWatchHandles = Array(activeWatchDriverIDs.values)
        let savedExprs = watchExpressions

        if !isSameScope && !oldWatchHandles.isEmpty {
            await driver.releaseVariableHandles(oldWatchHandles)
            activeWatchDriverIDs.removeAll()
        }

        // 1. Fetch fresh locals from driver
        let rawLocals = (try? await driver.fetchLocals(threadID: threadID, frameIndex: frameIndex)) ?? []
        var hydratedLocals: [VariableNode] = []
        hydratedLocals.reserveCapacity(rawLocals.count)
        for node in rawLocals {
            let hydrated = await rehydrateExpandedChildren(
                node: node,
                pathPrefix: "local:\(node.name)",
                using: driver,
                depth: 0
            )
            hydratedLocals.append(hydrated)
        }

        // 2. Refresh watch expressions
        var newWatches: [VariableNode] = []
        for expr in savedExprs {
            if let existing = try? await driver.createWatch(expression: expr, threadID: threadID, frameIndex: frameIndex) {
                activeWatchDriverIDs[expr] = existing.id
                let hydrated = await rehydrateExpandedChildren(
                    node: existing,
                    pathPrefix: "watch:\(expr)",
                    using: driver,
                    depth: 0
                )
                newWatches.append(hydrated)
            } else if driver.capabilities.supportsLiveEvaluation,
                      let eval = try? await driver.evaluateExpression(expr, threadID: threadID, frameIndex: frameIndex) {
                newWatches.append(VariableNode(
                    id: "watch-eval:\(expr)",
                    name: expr,
                    expression: expr,
                    typeName: eval.typeName ?? "auto",
                    value: eval.value
                ))
            }
        }

        // 3. Apply diff comparison per namespace (`local:` vs `watch:`) cleanly without key collisions
        var changedIDs: Set<String> = []
        var nextValues: [String: String] = [:]
        let priorValues = previousValuesByScopeKey

        func markDiffs(_ nodes: inout [VariableNode], prefix: String) {
            for i in nodes.indices {
                let nodeKey = "\(prefix):\(nodes[i].name)"
                nextValues[nodeKey] = nodes[i].value
                let changed = isSameScope && priorValues[nodeKey] != nil && priorValues[nodeKey] != nodes[i].value
                nodes[i].isChanged = changed
                if changed {
                    changedIDs.insert(nodes[i].id)
                }
                if var kids = nodes[i].children {
                    markDiffs(&kids, prefix: nodeKey)
                    nodes[i].children = kids
                }
            }
        }

        markDiffs(&hydratedLocals, prefix: "local")
        markDiffs(&newWatches, prefix: "watch")

        self.locals = hydratedLocals
        self.watches = newWatches
        self.previousValuesByScopeKey = nextValues
        self.lastScopeKey = scopeKey

        return (hydratedLocals, newWatches, changedIDs)
    }

    public func toggleExpansion(
        nodeID: String,
        using driver: any DebuggerDriver
    ) async -> (locals: [VariableNode], watches: [VariableNode], changedIDs: Set<String>) {
        if expandedIDs.contains(nodeID) {
            expandedIDs.remove(nodeID)
            setExpandedState(nodeID: nodeID, expanded: false, in: &locals)
            setExpandedState(nodeID: nodeID, expanded: false, in: &watches)
            if let path = findNodePath(nodeID: nodeID, in: locals, prefix: "local") ?? findNodePath(nodeID: nodeID, in: watches, prefix: "watch") {
                expandedPaths.remove(path)
            }
            return (locals, watches, collectChangedIDs(locals + watches))
        }

        expandedIDs.insert(nodeID)
        if let path = findNodePath(nodeID: nodeID, in: locals, prefix: "local") ?? findNodePath(nodeID: nodeID, in: watches, prefix: "watch") {
            expandedPaths.insert(path)
        }
        let needsFetch = needsChildrenFetch(nodeID: nodeID, in: locals) || needsChildrenFetch(nodeID: nodeID, in: watches)

        var fetchedChildren: [VariableNode] = []
        if needsFetch {
            fetchedChildren = (try? await driver.expandVariable(id: nodeID)) ?? []
        }

        attachChildrenAndExpand(
            nodeID: nodeID,
            children: needsFetch ? fetchedChildren : nil,
            in: &locals,
            prefix: "local"
        )
        attachChildrenAndExpand(
            nodeID: nodeID,
            children: needsFetch ? fetchedChildren : nil,
            in: &watches,
            prefix: "watch"
        )
        return (locals, watches, collectChangedIDs(locals + watches))
    }

    public func addWatch(
        expression: String,
        threadID: String?,
        frameIndex: Int,
        using driver: any DebuggerDriver
    ) async -> (locals: [VariableNode], watches: [VariableNode], changedIDs: Set<String>) {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return currentSnapshot() }

        if !watchExpressions.contains(trimmed) {
            watchExpressions.append(trimmed)
        }

        if let node = try? await driver.createWatch(expression: trimmed, threadID: threadID, frameIndex: frameIndex) {
            activeWatchDriverIDs[trimmed] = node.id
            watches.removeAll { $0.id == node.id || $0.expression == trimmed }
            watches.append(node)
            previousValuesByScopeKey["watch:\(trimmed)"] = node.value
            return (locals, watches, collectChangedIDs(locals + watches))
        }

        if driver.capabilities.supportsLiveEvaluation,
           let eval = try? await driver.evaluateExpression(trimmed, threadID: threadID, frameIndex: frameIndex) {
            let fallbackNode = VariableNode(
                id: "watch-eval:\(trimmed)",
                name: trimmed,
                expression: trimmed,
                typeName: eval.typeName ?? "auto",
                value: eval.value
            )
            watches.removeAll { $0.id == fallbackNode.id || $0.expression == trimmed }
            watches.append(fallbackNode)
            previousValuesByScopeKey["watch:\(trimmed)"] = fallbackNode.value
            return (locals, watches, collectChangedIDs(locals + watches))
        }

        return currentSnapshot()
    }

    public func removeWatch(
        id: String,
        using driver: any DebuggerDriver
    ) async -> (locals: [VariableNode], watches: [VariableNode], changedIDs: Set<String>) {
        if let expr = watches.first(where: { $0.id == id })?.expression {
            watchExpressions.removeAll { $0 == expr }
            if let handle = activeWatchDriverIDs.removeValue(forKey: expr) {
                await driver.releaseVariableHandles([handle])
            }
        }
        watches.removeAll { $0.id == id }
        expandedIDs.remove(id)
        if !id.hasPrefix("watch-eval:") {
            await driver.releaseVariableHandles([id])
        }
        return (locals, watches, collectChangedIDs(locals + watches))
    }

    // MARK: - Private Tree Helpers

    private func rehydrateExpandedChildren(
        node: VariableNode,
        pathPrefix: String,
        using driver: any DebuggerDriver,
        depth: Int
    ) async -> VariableNode {
        guard depth < 6 else { return node }
        let shouldExpand = expandedIDs.contains(node.id) || expandedPaths.contains(pathPrefix)

        var updated = node
        if shouldExpand && node.isExpandable {
            updated.isExpanded = true
            let kids = (try? await driver.expandVariable(id: node.id)) ?? node.children ?? []
            var hydratedKids: [VariableNode] = []
            hydratedKids.reserveCapacity(kids.count)
            for kid in kids {
                let sub = await rehydrateExpandedChildren(
                    node: kid,
                    pathPrefix: "\(pathPrefix):\(kid.name)",
                    using: driver,
                    depth: depth + 1
                )
                hydratedKids.append(sub)
            }
            updated.children = hydratedKids
        }
        return updated
    }

    private func setExpandedState(nodeID: String, expanded: Bool, in nodes: inout [VariableNode]) {
        for i in nodes.indices {
            if nodes[i].id == nodeID {
                nodes[i].isExpanded = expanded
                return
            }
            if var kids = nodes[i].children {
                setExpandedState(nodeID: nodeID, expanded: expanded, in: &kids)
                nodes[i].children = kids
            }
        }
    }

    private func needsChildrenFetch(nodeID: String, in nodes: [VariableNode]) -> Bool {
        for n in nodes {
            if n.id == nodeID {
                return n.isExpandable && (n.children == nil || (n.children?.isEmpty == true && n.childCount > 0))
            }
            if let kids = n.children, needsChildrenFetch(nodeID: nodeID, in: kids) {
                return true
            }
        }
        return false
    }

    private func attachChildrenAndExpand(
        nodeID: String,
        children: [VariableNode]?,
        in nodes: inout [VariableNode],
        prefix: String
    ) {
        for i in nodes.indices {
            let nodeKey = "\(prefix):\(nodes[i].name)"
            if nodes[i].id == nodeID {
                nodes[i].isExpanded = true
                if let children {
                    nodes[i].children = children.map { child in
                        var c = child
                        let key = "\(nodeKey):\(c.name)"
                        c.isChanged = previousValuesByScopeKey[key] != nil && previousValuesByScopeKey[key] != c.value
                        previousValuesByScopeKey[key] = c.value
                        return c
                    }
                }
                return
            }
            if var kids = nodes[i].children {
                attachChildrenAndExpand(nodeID: nodeID, children: children, in: &kids, prefix: nodeKey)
                nodes[i].children = kids
            }
        }
    }

    private func findNodePath(nodeID: String, in nodes: [VariableNode], prefix: String) -> String? {
        for n in nodes {
            let key = "\(prefix):\(n.name)"
            if n.id == nodeID { return key }
            if let kids = n.children, let found = findNodePath(nodeID: nodeID, in: kids, prefix: key) {
                return found
            }
        }
        return nil
    }

    private func collectChangedIDs(_ nodes: [VariableNode]) -> Set<String> {
        var ids: Set<String> = []
        for n in nodes {
            if n.isChanged { ids.insert(n.id) }
            if let kids = n.children {
                ids.formUnion(collectChangedIDs(kids))
            }
        }
        return ids
    }
}
