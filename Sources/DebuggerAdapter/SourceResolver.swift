import Foundation
import DebuggerCore

/// Adapter-owned source discovery, search-root index, tab cache, and hover resolver.
public actor SourceResolver {
    public let cache = SourceFileCache()

    private var openTabs: [OpenSourceDocument] = []
    private var activeTabID: String?
    private var activeLocation: SourceLocation?
    private var discoveredFiles: [SourceFileEntry] = []
    private var searchRoots: [String] = []
    private var isLoadingFiles: Bool = false
    private var filesError: String?
    private var refreshGeneration: UInt64 = 0
    private var lastHover: HoverInspectionResult?

    public init() {}

    public struct Snapshot: Sendable {
        public let activeLocation: SourceLocation?
        public let openTabs: [OpenSourceDocument]
        public let activeTabID: String?
        public let sourceFiles: [SourceFileEntry]
        public let isLoadingFiles: Bool
        public let filesError: String?
        public let searchRoots: [String]
        public let hoverResult: HoverInspectionResult?
    }

    public func snapshot() -> Snapshot {
        Snapshot(
            activeLocation: activeLocation,
            openTabs: openTabs,
            activeTabID: activeTabID,
            sourceFiles: discoveredFiles,
            isLoadingFiles: isLoadingFiles,
            filesError: filesError,
            searchRoots: searchRoots,
            hoverResult: lastHover
        )
    }

    public func currentSearchRoots() -> [String] {
        searchRoots
    }

    public func reset() async {
        await cache.clear()
        openTabs.removeAll()
        activeTabID = nil
        activeLocation = nil
        discoveredFiles.removeAll()
        searchRoots.removeAll()
        isLoadingFiles = false
        filesError = nil
        refreshGeneration &+= 1
        lastHover = nil
    }

    public func seedSearchRoots(from config: TargetConnectionConfig) {
        var candidates: [String] = []
        if !config.workingDirectory.isEmpty {
            candidates.append(config.workingDirectory)
        }
        if !config.executablePath.isEmpty {
            candidates.append((config.executablePath as NSString).deletingLastPathComponent)
        }
        if !config.symbolFilePath.isEmpty {
            candidates.append((config.symbolFilePath as NSString).deletingLastPathComponent)
        }

        for dir in candidates where !dir.isEmpty {
            let std = URL(fileURLWithPath: dir).standardizedFileURL.path
            if FileManager.default.fileExists(atPath: std), !searchRoots.contains(std) {
                searchRoots.append(std)
            }
        }
    }

    public func addSearchRoot(_ path: String) -> Snapshot {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        if !std.isEmpty && !searchRoots.contains(std) {
            searchRoots.append(std)
        }
        return snapshot()
    }

    public func removeSearchRoot(_ path: String) -> Snapshot {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        searchRoots.removeAll { $0 == path || $0 == std }
        return snapshot()
    }

    @discardableResult
    public func ingestClassPrepared(_ entry: SourceFileEntry) -> Snapshot {
        if !discoveredFiles.contains(where: { $0.id == entry.id || $0.displayPath == entry.displayPath }) {
            discoveredFiles.append(entry)
            discoveredFiles.sort { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
        }
        return snapshot()
    }

    public func beginRefreshSourceFiles() -> (generation: UInt64, snapshot: Snapshot) {
        refreshGeneration &+= 1
        let gen = refreshGeneration
        isLoadingFiles = true
        filesError = nil
        return (gen, snapshot())
    }

    public func refreshSourceFiles(using driver: any DebuggerDriver) async -> Snapshot {
        let (gen, _) = beginRefreshSourceFiles()
        var merged: [SourceFileEntry] = []
        var seenKeys: Set<String> = []
        var reportedError: String?

        func appendEntry(_ entry: SourceFileEntry) {
            let dedupKey = (entry.fullPath ?? entry.displayPath).lowercased()
            guard !dedupKey.isEmpty, seenKeys.insert(dedupKey).inserted else { return }
            merged.append(entry)
        }

        let currentRoots = searchRoots
        do {
            let driverEntries = try await driver.listSourceEntries()
            for entry in driverEntries {
                if entry.fullPath == nil,
                   let resolved = await cache.lines(
                       for: entry.displayPath,
                       relativeFile: entry.displayPath,
                       searchRoots: currentRoots,
                       driver: nil
                   ) {
                    appendEntry(SourceFileEntry(
                        id: resolved.resolvedPath,
                        fileName: entry.fileName,
                        displayPath: entry.displayPath,
                        fullPath: resolved.resolvedPath,
                        packageName: entry.packageName,
                        origin: .localFilesystem,
                        isResolvedOnDisk: true
                    ))
                } else {
                    appendEntry(entry)
                }
            }
        } catch {
            reportedError = error.localizedDescription
        }

        let diskEntries = await scanLocalSourceRoots(currentRoots)
        for disk in diskEntries {
            appendEntry(disk)
        }

        merged.sort { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }

        if refreshGeneration == gen {
            discoveredFiles = merged
            isLoadingFiles = false
            filesError = reportedError
        }
        return snapshot()
    }

    public func openSourceLocation(
        _ location: SourceLocation,
        using driver: (any DebuggerDriver)?
    ) async -> Snapshot {
        let pathKey = location.fullPath
        let doc = await resolveDocument(
            fullPath: pathKey,
            relativeFile: location.file,
            preferredTitle: (location.file as NSString).lastPathComponent,
            driver: driver
        )

        activeLocation = location
        if let doc {
            upsertTab(doc)
        }
        return snapshot()
    }

    public func openSourceFile(
        path: String,
        line: Int? = nil,
        using driver: (any DebuggerDriver)?
    ) async -> Snapshot {
        let doc = await resolveDocument(
            fullPath: path,
            relativeFile: URL(fileURLWithPath: path).lastPathComponent,
            preferredTitle: URL(fileURLWithPath: path).lastPathComponent,
            driver: driver
        )

        if let doc {
            upsertTab(doc)
            activeLocation = SourceLocation(
                file: doc.title,
                fullPath: doc.filePath,
                line: max(1, line ?? 1)
            )
        } else {
            let placeholder = OpenSourceDocument(
                id: path,
                title: URL(fileURLWithPath: path).lastPathComponent,
                filePath: path,
                origin: .symbolDebugInfo,
                content: "// Source file not found on disk: \(path)\n// Use 'Add Folder…' in the Sources browser to mount its source root.\n"
            )
            upsertTab(placeholder)
            activeLocation = SourceLocation(file: placeholder.title, fullPath: path, line: max(1, line ?? 1))
        }
        return snapshot()
    }

    public func selectTab(id: String) -> Snapshot {
        if openTabs.contains(where: { $0.id == id }) {
            activeTabID = id
        }
        return snapshot()
    }

    public func closeTab(id: String) -> Snapshot {
        if let idx = openTabs.firstIndex(where: { $0.id == id }) {
            openTabs.remove(at: idx)
            if activeTabID == id {
                activeTabID = openTabs.last?.id
            }
        }
        return snapshot()
    }

    public func clearHover() -> Snapshot {
        lastHover = nil
        return snapshot()
    }

    public func resolveHover(
        expression: String,
        filePath: String?,
        line: Int?,
        threadID: String?,
        frameIndex: Int,
        capabilities: SessionCapabilities,
        using driver: (any DebuggerDriver)?
    ) async -> Snapshot {
        guard capabilities.supportsLiveEvaluation, let driver else {
            lastHover = nil
            return snapshot()
        }

        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return snapshot() }

        let targetFile = filePath ?? activeLocation?.fullPath ?? ""
        let targetLine = line ?? activeLocation?.line ?? 1

        if let res = try? await driver.evaluateExpression(trimmed, threadID: threadID, frameIndex: frameIndex) {
            lastHover = HoverInspectionResult(
                expression: trimmed,
                typeName: res.typeName ?? "",
                value: res.value,
                filePath: targetFile,
                line: targetLine
            )
            return snapshot()
        }

        let lang = SourceLanguage.detect(fromPath: targetFile)
        if lang == .c || lang == .cpp || lang == .rust {
            if let addrRes = try? await driver.evaluateExpression("&(\(trimmed))", threadID: threadID, frameIndex: frameIndex) {
                lastHover = HoverInspectionResult(
                    expression: trimmed,
                    typeName: addrRes.typeName ?? "address",
                    value: addrRes.value,
                    filePath: targetFile,
                    line: targetLine
                )
                return snapshot()
            }
        }

        lastHover = nil
        return snapshot()
    }

    // MARK: - Private Helpers

    private func resolveDocument(
        fullPath: String,
        relativeFile: String?,
        preferredTitle: String,
        driver: (any DebuggerDriver)?
    ) async -> OpenSourceDocument? {
        guard let resolved = await cache.lines(
            for: fullPath,
            relativeFile: relativeFile,
            searchRoots: searchRoots,
            driver: driver
        ) else {
            return nil
        }

        let onDisk = FileManager.default.fileExists(atPath: resolved.resolvedPath)
        return OpenSourceDocument(
            id: resolved.resolvedPath,
            title: preferredTitle.isEmpty ? URL(fileURLWithPath: resolved.resolvedPath).lastPathComponent : preferredTitle,
            filePath: resolved.resolvedPath,
            origin: onDisk ? .localFilesystem : .driverCache,
            content: resolved.lines.joined(separator: "\n")
        )
    }

    private func upsertTab(_ doc: OpenSourceDocument) {
        if let idx = openTabs.firstIndex(where: { $0.id == doc.id || $0.filePath == doc.filePath }) {
            openTabs[idx] = doc
            activeTabID = doc.id
        } else {
            openTabs.append(doc)
            activeTabID = doc.id
        }
    }

    private func scanLocalSourceRoots(_ roots: [String]) async -> [SourceFileEntry] {
        let supportedExts: Set<String> = [
            "c", "h", "cc", "cpp", "cxx", "hpp", "s", "S", "asm",
            "rs", "go", "java", "kt", "swift", "py"
        ]
        let ignoredDirs: Set<String> = [".git", ".build", "build", "target", "node_modules", ".gradle", "out", "dist"]
        let fm = FileManager.default
        var results: [SourceFileEntry] = []
        let maxFiles = 1500

        for root in roots {
            let rootURL = URL(fileURLWithPath: root)
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            while let obj = enumerator.nextObject() as? URL {
                if results.count >= maxFiles { break }
                let isDir = (try? obj.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    if ignoredDirs.contains(obj.lastPathComponent) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                let ext = obj.pathExtension.lowercased()
                guard supportedExts.contains(ext) else { continue }
                let rel = obj.path.hasPrefix(root + "/") ? String(obj.path.dropFirst(root.count + 1)) : obj.lastPathComponent
                results.append(SourceFileEntry(
                    id: obj.path,
                    fileName: obj.lastPathComponent,
                    displayPath: rel,
                    fullPath: obj.path,
                    origin: .localFilesystem,
                    isResolvedOnDisk: true
                ))
            }
        }
        return results
    }
}
