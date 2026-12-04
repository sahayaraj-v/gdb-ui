import Foundation

/// Loads and caches source files from local disk (with smart search roots) before falling back to backend virtual source.
public actor SourceFileCache {
    private var cache: [String: (resolvedPath: String, lines: [String])] = [:]

    public init() {}

    public func lines(
        for fullPath: String,
        relativeFile: String? = nil,
        searchRoots: [String] = [],
        driver: (any DebuggerDriver)? = nil
    ) async -> (resolvedPath: String, lines: [String])? {
        if let cached = cache[fullPath] {
            return cached
        }

        // 1. Check exact paths on local disk FIRST (fast, zero driver round-trip)
        let fm = FileManager.default
        for direct in [fullPath, relativeFile].compactMap({ $0 }) where !direct.isEmpty {
            if fm.fileExists(atPath: direct),
               let content = try? String(contentsOfFile: direct, encoding: .utf8) {
                let entry = (direct, content.components(separatedBy: .newlines))
                cache[fullPath] = entry
                return entry
            }
        }

        // 2. Search relative to symbol directory, working directory, and user-chosen source roots
        let candidateSuffixes = buildSuffixCandidates(fullPath: fullPath, relativeFile: relativeFile)
        let subRoots = ["", "src/main/java", "src/test/java", "src/main/kotlin", "src"]
        for root in searchRoots where !root.isEmpty {
            for sub in subRoots {
                let effectiveRoot = sub.isEmpty ? root : (root as NSString).appendingPathComponent(sub)
                for suffix in candidateSuffixes {
                    let candidate = (effectiveRoot as NSString).appendingPathComponent(suffix)
                    if fm.fileExists(atPath: candidate),
                       let content = try? String(contentsOfFile: candidate, encoding: .utf8) {
                        let entry = (candidate, content.components(separatedBy: .newlines))
                        cache[fullPath] = entry
                        return entry
                    }
                }
            }
        }

        // 3. Fallback to driver-provided virtual source (Mock fixtures or SSH/remote GDB `list`)
        if let virtual = await driver?.fetchVirtualSource(path: fullPath) {
            let entry = (fullPath, virtual.components(separatedBy: .newlines))
            cache[fullPath] = entry
            return entry
        }
        if let rel = relativeFile, rel != fullPath,
           let virtual = await driver?.fetchVirtualSource(path: rel) {
            let entry = (rel, virtual.components(separatedBy: .newlines))
            cache[fullPath] = entry
            return entry
        }

        return nil
    }

    public func clear() {
        cache.removeAll()
    }

    private func buildSuffixCandidates(fullPath: String, relativeFile: String?) -> [String] {
        var suffixes: [String] = []
        if let rel = relativeFile, !rel.isEmpty {
            let cleaned = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
            suffixes.append(cleaned)
        }
        let comps = (fullPath as NSString).pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let maxDepth = min(4, comps.count)
        if maxDepth >= 1 {
            for depth in stride(from: maxDepth, through: 1, by: -1) {
                let suffix = comps.suffix(depth).joined(separator: "/")
                if !suffixes.contains(suffix) {
                    suffixes.append(suffix)
                }
            }
        }
        return suffixes
    }
}
