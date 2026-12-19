import Foundation

/// A separate profile even when the Intel app is launched directly from Finder.
/// Never migrate, fall back to, or prune the official app's files.
enum VJDeckStorage {
    static let profile = "VJDeckIntelOptimized181"

    #if VJDECK_TESTING
    private static let testCaches = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(profile)-Cache-Tests-\(UUID().uuidString)", isDirectory: true)
    #endif

    static func cacheRoot(fileManager: FileManager = .default) -> URL {
        #if VJDECK_TESTING
        return testCaches
        #else
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return caches.appendingPathComponent(profile, isDirectory: true)
        #endif
    }

    static var waveforms: URL {
        cacheRoot().appendingPathComponent("waveforms", isDirectory: true)
    }
}
