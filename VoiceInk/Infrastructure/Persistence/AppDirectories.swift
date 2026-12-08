import Foundation

enum AppDirectories {
    private static let applicationSupport =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support", isDirectory: true)

    // Model downloads, shared by every build.
    static let downloads = applicationSupport.appendingPathComponent("io.forit.dictate", isDirectory: true)

    // Separate in Debug so dev schema changes never reach release data.
    static let data: URL = {
        #if DEBUG
            return applicationSupport.appendingPathComponent("io.forit.dictate.dev", isDirectory: true)
        #else
            return downloads
        #endif
    }()

    static let recordings = data.appendingPathComponent("Recordings", isDirectory: true)
}
