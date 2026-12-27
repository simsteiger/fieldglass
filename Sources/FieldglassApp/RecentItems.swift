import AppKit
import Foundation
import FieldglassCore

// MARK: - Persistent Recent Files & Folders Store (zero main-thread filesystem I/O)

struct RecentOpenItem: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var paths: [String]
    var title: String
    var parentPath: String
    var formatBadge: String
    var detailBadge: String
    var isDirectory: Bool
    var isRemoteVolume: Bool
    var lastOpened: Date

    var urls: [URL] { paths.map { URL(fileURLWithPath: $0) } }

    var relativeTimeString: String {
        RecentItemsStore.relativeTime(from: lastOpened)
    }
}

struct RecentFolderItem: Codable, Identifiable, Equatable, Sendable {
    var id: String { path }
    var path: String
    var name: String
    var parentPath: String
    var subtitle: String
    var isRemoteVolume: Bool
    var lastOpened: Date

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    var relativeTimeString: String {
        RecentItemsStore.relativeTime(from: lastOpened)
    }
}

enum RecentItemsStore {
    private static let filesKey = "FGRecentOpenItems"
    private static let foldersKey = "FGRecentOpenFolders"
    private static let projectsKey = "FGRecentProjects"
    static let maxFiles = 12
    static let maxFolders = 8
    static let maxProjects = 12

    /// Set true by automated `--gui-self-test` so test fixtures never overwrite the user's real history.
    @MainActor static var suppressRecording = false

    static func loadFiles() -> [RecentOpenItem] {
        guard let data = UserDefaults.standard.data(forKey: filesKey),
              let decoded = try? JSONDecoder().decode([RecentOpenItem].self, from: data) else { return [] }
        return decoded
    }

    static func loadFolders() -> [RecentFolderItem] {
        guard let data = UserDefaults.standard.data(forKey: foldersKey),
              let decoded = try? JSONDecoder().decode([RecentFolderItem].self, from: data) else { return [] }
        return decoded
    }

    static func loadProjects() -> [RecentOpenItem] {
        guard let data = UserDefaults.standard.data(forKey: projectsKey),
              let decoded = try? JSONDecoder().decode([RecentOpenItem].self, from: data) else { return [] }
        return decoded
    }

    static func saveFiles(_ items: [RecentOpenItem]) {
        if let data = try? JSONEncoder().encode(Array(items.prefix(maxFiles))) {
            UserDefaults.standard.set(data, forKey: filesKey)
        }
    }

    static func saveFolders(_ items: [RecentFolderItem]) {
        if let data = try? JSONEncoder().encode(Array(items.prefix(maxFolders))) {
            UserDefaults.standard.set(data, forKey: foldersKey)
        }
    }

    static func saveProjects(_ items: [RecentOpenItem]) {
        if let data = try? JSONEncoder().encode(Array(items.prefix(maxProjects))) {
            UserDefaults.standard.set(data, forKey: projectsKey)
        }
    }

    static func clearFiles() { UserDefaults.standard.removeObject(forKey: filesKey) }
    static func clearFolders() { UserDefaults.standard.removeObject(forKey: foldersKey) }
    static func clearProjects() { UserDefaults.standard.removeObject(forKey: projectsKey) }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: filesKey)
        UserDefaults.standard.removeObject(forKey: foldersKey)
        UserDefaults.standard.removeObject(forKey: projectsKey)
    }

    @MainActor
    static func recordProject(url: URL, detail: String, projects: inout [RecentOpenItem]) {
        guard !suppressRecording else { return }
        let std = url.standardizedFileURL
        let item = RecentOpenItem(
            id: std.path,
            paths: [std.path],
            title: std.deletingPathExtension().lastPathComponent,
            parentPath: shortenHome(std.deletingLastPathComponent().path),
            formatBadge: "PROJECT",
            detailBadge: detail,
            isDirectory: std.hasDirectoryPath,
            isRemoteVolume: looksRemote(std.path),
            lastOpened: Date()
        )
        projects.removeAll { $0.id == item.id }
        projects.insert(item, at: 0)
        if projects.count > maxProjects { projects = Array(projects.prefix(maxProjects)) }
        saveProjects(projects)
    }

    static func shortenHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    /// Pure string heuristic so rendering WelcomeView never blocks on an unmounted SMB/NFS volume.
    static func looksRemote(_ path: String) -> Bool {
        if path.hasPrefix("/Volumes/") {
            let rest = path.dropFirst("/Volumes/".count)
            let vol = rest.split(separator: "/").first.map(String.init) ?? ""
            if vol.isEmpty || vol == "Macintosh HD" || vol == "Data" { return false }
            return true
        }
        return path.hasPrefix("/net/") || path.hasPrefix("/Network/")
    }

    static func relativeTime(from date: Date, now: Date = Date()) -> String {
        let sec = max(0, Int(now.timeIntervalSince(date)))
        if sec < 60 { return "Just now" }
        if sec < 3600 { return "\(sec / 60)m ago" }
        if sec < 86_400 { return "\(sec / 3600)h ago" }
        let days = sec / 86_400
        if days == 1 { return "Yesterday" }
        if days < 14 { return "\(days)d ago" }
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM d"
        return fmt.string(from: date)
    }

    @MainActor
    static func recordOpen(
        requestedURLs: [URL],
        bundle: ChannelBundle,
        files: inout [RecentOpenItem],
        folders: inout [RecentFolderItem]
    ) {
        guard !suppressRecording else { return }
        let now = Date()
        let canonical = requestedURLs.map(\.standardizedFileURL)
        guard let first = canonical.first else { return }
        let paths = canonical.map(\.path)
        let id = paths.sorted().joined(separator: "\n")

        // Determine format & detail badges cleanly from the loaded bundle (no extra disk I/O!)
        let isDir = canonical.count == 1 && first.hasDirectoryPath
        let firstExt = first.pathExtension.lowercased()
        let isSpatialBundle = canonical.count == 1 && firstExt == "fgspatial"
        let isProjectBundle = canonical.count == 1 && firstExt == "fgproject"
        let isZarrPackage = canonical.count == 1 && (firstExt == "zarr" || bundle.fileFormat == "OME-Zarr")
        let isPackageDir = isSpatialBundle || isProjectBundle || isZarrPackage
        let fmt: String
        if isSpatialBundle {
            fmt = "FGSPATIAL"
        } else if isProjectBundle {
            fmt = "PROJECT"
        } else if isZarrPackage {
            fmt = "OME-ZARR"
        } else if let ff = bundle.fileFormat, !ff.isEmpty {
            fmt = ff.uppercased()
        } else if isDir {
            fmt = "FOLDER"
        } else if firstExt == "ims" {
            fmt = "IMS"
        } else if bundle.channels.count > 1 && paths.count > 1 {
            fmt = "STACK"
        } else {
            fmt = "TIFF"
        }

        var detailParts: [String] = []
        if bundle.isLabelMask {
            detailParts.append("Mask · \(bundle.maskCellCount) cells")
        } else if bundle.isStandardRGB {
            detailParts.append("\(bundle.width)×\(bundle.height) · RGB")
        } else {
            detailParts.append("\(bundle.width)×\(bundle.height)")
            detailParts.append("\(bundle.channels.count) ch")
            if let z = bundle.stackDimensions?.sizeZ, z > 1 {
                detailParts.append("\(z)Z")
            }
            if let t = bundle.stackDimensions?.sizeT, t > 1 {
                detailParts.append("\(t)T")
            }
        }

        let title: String
        if paths.count > 1 {
            title = "\(paths.count) files · \(bundle.title)"
        } else {
            title = first.lastPathComponent
        }

        let parentURL = isDir ? first.deletingLastPathComponent() : first.deletingLastPathComponent()
        let remote = looksRemote(first.path)

        let item = RecentOpenItem(
            id: id,
            paths: paths,
            title: title,
            parentPath: shortenHome(parentURL.path),
            formatBadge: fmt,
            detailBadge: detailParts.joined(separator: " · "),
            isDirectory: isDir && !isPackageDir,
            isRemoteVolume: remote,
            lastOpened: now
        )
        files.removeAll { $0.id == item.id }
        files.insert(item, at: 0)
        if files.count > maxFiles { files = Array(files.prefix(maxFiles)) }
        saveFiles(files)

        // Sync native macOS Dock / system recent document URL off the critical first-frame paint path.
        let recentDocURL = first
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            NSDocumentController.shared.noteNewRecentDocumentURL(recentDocURL)
        }

        // Record parent folder (and experiment root if different) into Recent Folders
        // Never add `.zarr`, `.fgspatial`, or `.fgproject` package directories as browsable folders!
        var folderCandidates: [(URL, String)] = []
        let primaryFolder: URL = {
            if isDir && !isPackageDir { return first }
            if isPackageDir { return first.deletingLastPathComponent() }
            if bundle.sourceDirectory.pathExtension.lowercased() == "zarr"
                || bundle.fileFormat == "OME-Zarr" {
                return bundle.sourceDirectory.deletingLastPathComponent()
            }
            return bundle.sourceDirectory
        }()
        folderCandidates.append((primaryFolder.standardizedFileURL, "Last: \(first.lastPathComponent)"))
        if let expRoot = bundle.dipsOverview?.experimentRoot.standardizedFileURL,
           expRoot.path != primaryFolder.standardizedFileURL.path {
            folderCandidates.append((expRoot, "DIPS experiment"))
        }
        for (folderURL, subtitle) in folderCandidates {
            let folderItem = RecentFolderItem(
                path: folderURL.path,
                name: folderURL.lastPathComponent,
                parentPath: shortenHome(folderURL.deletingLastPathComponent().path),
                subtitle: subtitle,
                isRemoteVolume: looksRemote(folderURL.path),
                lastOpened: now
            )
            folders.removeAll { $0.path == folderItem.path }
            folders.insert(folderItem, at: 0)
        }
        if folders.count > maxFolders { folders = Array(folders.prefix(maxFolders)) }
        saveFolders(folders)
    }
}
