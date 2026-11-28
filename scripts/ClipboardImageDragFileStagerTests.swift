import AppKit
import Foundation
import UniformTypeIdentifiers

// Minimal stubs so ClipboardImageDragFileStager compiles standalone in swiftc tests.
enum ClipboardContentType {
    case image
}

struct ClipboardItem {
    let id: UUID
    let contentType: ClipboardContentType
    let contentHash: String
    let customTitle: String?
    let imageUTType: String?
}

final class StorageManager: @unchecked Sendable {
    static let shared = StorageManager()
    func loadImageData(id: UUID) async -> Data? { nil }
}

@main
enum ClipboardImageDragFileStagerTests {
    static func main() throws {
        try testWebNativeFormatsPreserved()
        try testTIFFTranscodedToPNGForChrome()
        testFileNameSanitization()
        try testStageCacheAndRestageAfterDeletion()
        try testDirectoryPruning()
        print("ClipboardImageDragFileStagerTests passed")
    }

    private static func makeSampleBitmap() -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4,
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.setColor(NSColor(srgbRed: 0, green: 0.4, blue: 1, alpha: 1), atX: 0, y: 0)
        return rep
    }

    private static func testWebNativeFormatsPreserved() throws {
        let rep = makeSampleBitmap()
        let pngData = rep.representation(using: .png, properties: [:])!
        let jpgData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])!

        let pngPayload = ClipboardImageDragFileStager.resolveDragPayload(
            from: pngData,
            fallbackUTType: nil
        )
        precondition(pngPayload?.fileExtension == "png")
        precondition(pngPayload?.utTypeIdentifier == UTType.png.identifier)
        precondition(pngPayload?.data == pngData)

        let jpgPayload = ClipboardImageDragFileStager.resolveDragPayload(
            from: jpgData,
            fallbackUTType: UTType.png.identifier
        )
        precondition(jpgPayload?.fileExtension == "jpg")
        precondition(jpgPayload?.utTypeIdentifier == UTType.jpeg.identifier)
        precondition(jpgPayload?.data == jpgData)
    }

    private static func testTIFFTranscodedToPNGForChrome() throws {
        let rep = makeSampleBitmap()
        let tiffData = rep.tiffRepresentation!

        let payload = ClipboardImageDragFileStager.resolveDragPayload(
            from: tiffData,
            fallbackUTType: UTType.tiff.identifier
        )
        precondition(payload != nil)
        precondition(payload?.fileExtension == "png")
        precondition(payload?.utTypeIdentifier == UTType.png.identifier)
        precondition(payload?.data.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)
    }

    private static func testFileNameSanitization() {
        let id = UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")!

        precondition(
            ClipboardImageDragFileStager.makeFileName(
                customTitle: nil,
                itemID: id,
                fileExtension: "png"
            ) == "Clipaste-12345678.png"
        )
        precondition(
            ClipboardImageDragFileStager.makeFileName(
                customTitle: "  ..设计/稿:v1  ",
                itemID: id,
                fileExtension: "png"
            ) == "设计 稿 v1.png"
        )
        precondition(
            ClipboardImageDragFileStager.makeFileName(
                customTitle: "photo.jpg",
                itemID: id,
                fileExtension: "jpg"
            ) == "photo.jpg"
        )
    }

    private static func testStageCacheAndRestageAfterDeletion() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipaste-drag-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let rep = makeSampleBitmap()
        let tiffData = rep.tiffRepresentation!
        final class LoadCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let counter = LoadCounter()

        let stager = ClipboardImageDragFileStager(
            baseDirectoryURL: tempDir,
            imageDataLoader: { _ in
                counter.increment()
                return tiffData
            }
        )

        let id = UUID()
        let first = stager.stagedFileSynchronously(
            id: id,
            contentHash: "hash-1",
            customTitle: "Chrome Screenshot",
            imageUTType: UTType.tiff.identifier
        )
        precondition(first != nil)
        precondition(first?.url.lastPathComponent == "Chrome Screenshot.png")
        precondition(FileManager.default.fileExists(atPath: first!.url.path))
        precondition(counter.count == 1)

        // Second call hits cache without reloading.
        let second = stager.stagedFileSynchronously(
            id: id,
            contentHash: "hash-1",
            customTitle: "Chrome Screenshot",
            imageUTType: UTType.tiff.identifier
        )
        precondition(second == first)
        precondition(counter.count == 1)

        // Simulate Finder moving/deleting the staged file; next drag re-stages it.
        try FileManager.default.removeItem(at: first!.url)
        let third = stager.stagedFileSynchronously(
            id: id,
            contentHash: "hash-1",
            customTitle: "Chrome Screenshot",
            imageUTType: UTType.tiff.identifier
        )
        precondition(third != nil)
        precondition(FileManager.default.fileExists(atPath: third!.url.path))
        precondition(counter.count == 2)
    }

    private static func testDirectoryPruning() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipaste-drag-prune-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fm = FileManager.default
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        for index in 0..<5 {
            let dir = tempDir.appendingPathComponent("item-\(index)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let date = Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 10))
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: dir.path)
        }

        ClipboardImageDragFileStager.pruneOldDirectories(
            in: tempDir,
            preserving: "item-0",
            maxCount: 2
        )

        let remaining = try fm.contentsOfDirectory(atPath: tempDir.path).sorted()
        precondition(remaining.contains("item-0"))
        precondition(remaining.contains("item-4"))
        precondition(remaining.contains("item-3"))
        precondition(!remaining.contains("item-1"))
        precondition(!remaining.contains("item-2"))
    }
}
