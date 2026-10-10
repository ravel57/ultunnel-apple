import Foundation

public enum FilePath {
    #if os(tvOS)
        public static let packageName = "ru.ravel57.ultunnel.tvos"
    #else
        public static let packageName = "ru.ravel57.ultunnel.ios"
    #endif
}

public extension FilePath {
    static let groupName = "group.\(packageName)"

    private static var defaultSharedDirectory: URL {
        if let groupDirectory = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: FilePath.groupName
        ) {
            return groupDirectory
        }

        return FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first!
    }

    #if os(iOS)
        public static let sharedDirectory: URL = defaultSharedDirectory
    #elseif os(tvOS)
        public static let sharedDirectory: URL = defaultSharedDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
    #elseif os(macOS)
        public static var sharedDirectory: URL = defaultSharedDirectory
    #endif

    #if os(iOS)
        public static let cacheDirectory: URL = sharedDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
    #elseif os(tvOS)
        public static let cacheDirectory: URL = sharedDirectory
    #elseif os(macOS)
        public static var cacheDirectory: URL {
            sharedDirectory
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)
        }
    #endif

    #if os(macOS)
        public static var workingDirectory: URL {
            cacheDirectory.appendingPathComponent("Working", isDirectory: true)
        }
    #else
        public static let workingDirectory: URL = cacheDirectory
            .appendingPathComponent("Working", isDirectory: true)
    #endif

    public static var iCloudDirectory: URL {
        FileManager.default
            .url(forUbiquityContainerIdentifier: nil)?
            .appendingPathComponent("Documents", isDirectory: true)
        ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    public static func createDirectoriesIfNeeded() {
        let directories = [
            sharedDirectory,
            cacheDirectory,
            workingDirectory
        ]

        for directory in directories {
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }
}

public extension URL {
    var fileName: String {
        var path = relativePath

        if let index = path.lastIndex(of: "/") {
            path = String(path[path.index(index, offsetBy: 1)...])
        }

        return path
    }
}
