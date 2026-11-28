import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct StagedDragImageFile: Sendable, Equatable {
    let url: URL
    let utTypeIdentifier: String
}

struct DragImagePayload: Sendable, Equatable {
    let data: Data
    let fileExtension: String
    let utTypeIdentifier: String
}

/// 将剪贴板中的图片记录落盘为 Chrome / Finder / Electron 等应用可直接识别的本地图片文件。
/// Chrome (Chromium) 在拖拽进入时同步读取 `public.file-url`，仅注册内存数据无法被网页上传控件接收。
/// 同时将 TIFF/HEIC 等非 Web 常见格式转为 PNG，避免网页上传控件拒绝。
final class ClipboardImageDragFileStager: @unchecked Sendable {
    static let shared = ClipboardImageDragFileStager()

    private struct CacheKey: Hashable, Sendable {
        let id: UUID
        let contentHash: String
        let customTitle: String?
        let imageUTType: String?
    }

    private static let maxCachedItemDirectories = 32
    private static let webNativeImageTypes: [(identifier: String, fileExtension: String)] = [
        (UTType.png.identifier, "png"),
        (UTType.jpeg.identifier, "jpg"),
        (UTType.gif.identifier, "gif"),
        (UTType.webP.identifier, "webp")
    ]

    private let baseDirectoryURL: URL
    private let fileManager: FileManager
    private let imageDataLoader: @Sendable (UUID) async -> Data?
    private let lock = NSLock()
    private var cachedFiles: [CacheKey: StagedDragImageFile] = [:]
    private var inFlightTasks: [CacheKey: Task<StagedDragImageFile?, Never>] = [:]

    init(
        baseDirectoryURL: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipaste-drag", isDirectory: true),
        fileManager: FileManager = .default,
        imageDataLoader: @escaping @Sendable (UUID) async -> Data? = { id in
            await StorageManager.shared.loadImageData(id: id)
        }
    ) {
        self.baseDirectoryURL = baseDirectoryURL
        self.fileManager = fileManager
        self.imageDataLoader = imageDataLoader
    }

    func prefetch(item: ClipboardItem) {
        guard item.contentType == .image else { return }
        let key = CacheKey(
            id: item.id,
            contentHash: item.contentHash,
            customTitle: item.customTitle,
            imageUTType: item.imageUTType
        )
        guard existingCachedFile(for: key) == nil else { return }
        _ = startOrJoinStagingTask(for: key)
    }

    func stagedFileSynchronously(
        for item: ClipboardItem,
        timeout: TimeInterval = 1.5
    ) -> StagedDragImageFile? {
        guard item.contentType == .image else { return nil }
        return stagedFileSynchronously(
            id: item.id,
            contentHash: item.contentHash,
            customTitle: item.customTitle,
            imageUTType: item.imageUTType,
            timeout: timeout
        )
    }

    func stagedFileSynchronously(
        id: UUID,
        contentHash: String,
        customTitle: String?,
        imageUTType: String?,
        timeout: TimeInterval = 1.5
    ) -> StagedDragImageFile? {
        let key = CacheKey(
            id: id,
            contentHash: contentHash,
            customTitle: customTitle,
            imageUTType: imageUTType
        )
        if let cached = existingCachedFile(for: key) {
            return cached
        }

        let task = startOrJoinStagingTask(for: key)
        let semaphore = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable { var value: StagedDragImageFile? }
        let box = ResultBox()

        Task.detached(priority: .userInitiated) {
            box.value = await task.value
            semaphore.signal()
        }

        return semaphore.wait(timeout: .now() + timeout) == .success ? box.value : nil
    }

    // MARK: - Payload & Filename Resolution

    nonisolated static func resolveDragPayload(
        from data: Data,
        fallbackUTType: String?
    ) -> DragImagePayload? {
        guard !data.isEmpty else { return nil }

        let detectedUTType = detectUTType(from: data)
        let candidateUTType = detectedUTType ?? fallbackUTType

        if let candidateUTType,
           let matched = webNativeImageTypes.first(where: { $0.identifier == candidateUTType }) {
            return DragImagePayload(
                data: data,
                fileExtension: matched.fileExtension,
                utTypeIdentifier: matched.identifier
            )
        }

        if let pngData = transcodeToPNG(data) {
            return DragImagePayload(
                data: pngData,
                fileExtension: "png",
                utTypeIdentifier: UTType.png.identifier
            )
        }

        let fallbackExtension = preferredFileExtension(for: candidateUTType)
        return DragImagePayload(
            data: data,
            fileExtension: fallbackExtension,
            utTypeIdentifier: candidateUTType ?? UTType.png.identifier
        )
    }

    nonisolated static func makeFileName(
        customTitle: String?,
        itemID: UUID,
        fileExtension: String
    ) -> String {
        let normalizedExt = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let safeExt = normalizedExt.isEmpty ? "png" : normalizedExt

        if let sanitizedTitle = sanitizeTitle(customTitle) {
            let suffix = ".\(safeExt)"
            return sanitizedTitle.lowercased().hasSuffix(suffix)
                ? sanitizedTitle
                : "\(sanitizedTitle)\(suffix)"
        }

        return "Clipaste-\(itemID.uuidString.prefix(8)).\(safeExt)"
    }

    // MARK: - Private

    private func existingCachedFile(for key: CacheKey) -> StagedDragImageFile? {
        let cached = lock.withLock { cachedFiles[key] }
        guard let cached else { return nil }
        if fileManager.fileExists(atPath: cached.url.path) {
            return cached
        }
        lock.withLock {
            if cachedFiles[key] == cached { cachedFiles.removeValue(forKey: key) }
        }
        return nil
    }

    private func startOrJoinStagingTask(for key: CacheKey) -> Task<StagedDragImageFile?, Never> {
        lock.withLock {
            if let existing = inFlightTasks[key] { return existing }

            let loader = imageDataLoader
            let baseDirectory = baseDirectoryURL
            let task = Task.detached(priority: .userInitiated) { [weak self] () -> StagedDragImageFile? in
                defer { self?.clearInFlightTask(for: key) }

                guard let rawData = await loader(key.id),
                      let payload = Self.resolveDragPayload(from: rawData, fallbackUTType: key.imageUTType) else {
                    return nil
                }

                let fileName = Self.makeFileName(
                    customTitle: key.customTitle,
                    itemID: key.id,
                    fileExtension: payload.fileExtension
                )
                let itemDirectory = baseDirectory.appendingPathComponent(key.id.uuidString, isDirectory: true)
                let fileURL = itemDirectory.appendingPathComponent(fileName)

                do {
                    try FileManager.default.createDirectory(at: itemDirectory, withIntermediateDirectories: true)
                    try payload.data.write(to: fileURL, options: .atomic)
                    let staged = StagedDragImageFile(url: fileURL, utTypeIdentifier: payload.utTypeIdentifier)
                    self?.storeCachedFile(staged, for: key)
                    Self.pruneOldDirectories(
                        in: baseDirectory,
                        preserving: itemDirectory.lastPathComponent,
                        maxCount: Self.maxCachedItemDirectories
                    )
                    return staged
                } catch {
                    return nil
                }
            }

            inFlightTasks[key] = task
            return task
        }
    }

    private func storeCachedFile(_ file: StagedDragImageFile, for key: CacheKey) {
        lock.withLock { cachedFiles[key] = file }
    }

    private func clearInFlightTask(for key: CacheKey) {
        lock.withLock { _ = inFlightTasks.removeValue(forKey: key) }
    }

    nonisolated private static func detectUTType(from data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceGetType(source) as String?
    }

    nonisolated private static func transcodeToPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination) ? (output as Data) : nil
    }

    nonisolated private static func preferredFileExtension(for utTypeIdentifier: String?) -> String {
        utTypeIdentifier.flatMap { UTType($0)?.preferredFilenameExtension } ?? "png"
    }

    nonisolated private static func sanitizeTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        let forbidden = CharacterSet(charactersIn: "/:\\\n\r\t").union(.controlCharacters)
        let cleaned = title
            .components(separatedBy: forbidden)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return cleaned.isEmpty ? nil : String(cleaned.prefix(80))
    }

    nonisolated static func pruneOldDirectories(
        in baseDirectory: URL,
        preserving preservedName: String,
        maxCount: Int
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let directories = entries.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard directories.count > maxCount else { return }

        let sorted = directories.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for directory in sorted.dropFirst(maxCount) where directory.lastPathComponent != preservedName {
            try? fm.removeItem(at: directory)
        }
    }
}
