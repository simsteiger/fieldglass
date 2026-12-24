import Darwin
import Foundation

/// The bundled HDF5 build is not thread-safe. Never access a symbol (including
/// H5open and every close) outside withLibrary. No native handles are cached.
struct HDF5Bindings: Sendable {
    typealias ID = Int64
    typealias Name = UnsafePointer<CChar>
    typealias Dims = UnsafePointer<UInt64>
    typealias GetID = @convention(c) (ID) -> ID
    typealias Status = @convention(c) (ID) -> Int32
    typealias Open = @convention(c) (ID, Name, ID) -> ID

    let fileOpen: @convention(c) (Name, UInt32, ID) -> ID
    let fileClose, groupClose, datasetClose, spaceClose, typeClose, attrClose, propertyClose: Status
    let groupOpen, datasetOpen, attrOpen: Open
    let groupCount: @convention(c) (ID, UnsafeMutablePointer<UInt64>) -> Int32
    let groupName: @convention(c) (ID, UInt64, UnsafeMutablePointer<CChar>, Int) -> Int
    let linkExists: @convention(c) (ID, Name, ID) -> Int32
    let hasAttribute: @convention(c) (ID, Name) -> Int32
    let attrType, attrSpace, spacePoints, datasetType, datasetSpace, propertyList: GetID
    let typeSize: @convention(c) (ID) -> Int
    let typeClass, typeSign, isVariableString, rank, layout: Status
    let attrRead: @convention(c) (ID, ID, UnsafeMutableRawPointer) -> Int32
    let dimensions: @convention(c) (ID, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>?) -> Int32
    let chunks: @convention(c) (ID, Int32, UnsafeMutablePointer<UInt64>) -> Int32
    let createSpace: @convention(c) (Int32, Dims, Dims?) -> ID
    let select: @convention(c) (ID, Int32, Dims, Dims?, Dims, Dims?) -> Int32
    let read: @convention(c) (ID, ID, ID, ID, ID, UnsafeMutableRawPointer) -> Int32
    let uint16, uint8, float32: ID

    private static let queue = DispatchQueue(label: "de.simonsteiger.fieldglass.hdf5")
    private static let library = Result { try HDF5Bindings() }

    static func withLibrary<T>(_ url: URL, _ body: (Self) throws -> T) throws -> T {
        try queue.sync {
            let api: Self
            do { api = try library.get() }
            catch { throw FieldglassError.fileUnreadable(url, error.localizedDescription) }
            return try body(api)
        }
    }

    private struct Unavailable: LocalizedError {
        let detail: String
        var errorDescription: String? { "HDF5 initialization failed (\(detail))." }
    }

    private static func findHDF5Dylib(in directory: String) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        let candidates = entries
            .filter { $0.hasPrefix("libhdf5") && $0.hasSuffix(".dylib") && !$0.contains("_hl") }
            .sorted { a, b in
                // Prefer exact libhdf5.310 / versioned dylibs deterministically (newest version first).
                if a == "libhdf5.310.dylib" { return true }
                if b == "libhdf5.310.dylib" { return false }
                return a > b
            }
        guard let first = candidates.first else { return nil }
        return (directory as NSString).appendingPathComponent(first)
    }

    private init() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidateDirs: [String] = []
        if let fw = Bundle.main.privateFrameworksURL?.path { candidateDirs.append(fw) }
        candidateDirs.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks").path)
        // Also check parent app's Contents/Frameworks when loaded from Contents/PlugIns/*.appex.
        candidateDirs.append(
            Bundle.main.bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Frameworks").path
        )
        candidateDirs.append("/Applications/Fieldglass.app/Contents/Frameworks")
        let fgLibDir = "\(home)/.fieldglass/env/lib"
        if let pyDirs = try? FileManager.default.contentsOfDirectory(atPath: fgLibDir) {
            for pyDir in pyDirs where pyDir.hasPrefix("python") {
                candidateDirs.append("\(fgLibDir)/\(pyDir)/site-packages/h5py/.dylibs")
            }
        }
        var paths: [String] = []
        var seen = Set<String>()
        for dir in candidateDirs {
            if let found = Self.findHDF5Dylib(in: dir), seen.insert(found).inserted {
                paths.append(found)
            }
        }
        for fallback in [
            "/opt/homebrew/opt/hdf5/lib/libhdf5.dylib",
            "/opt/homebrew/lib/libhdf5.dylib",
            "/usr/local/opt/hdf5/lib/libhdf5.dylib",
            "/usr/local/lib/libhdf5.dylib",
        ] where seen.insert(fallback).inserted {
            paths.append(fallback)
        }
        // Keep the library loaded for the process lifetime, as its function pointers are cached.
        var libraryHandle: UnsafeMutableRawPointer?
        for path in paths where libraryHandle == nil {
            libraryHandle = dlopen(path, RTLD_NOW | RTLD_LOCAL)
        }
        guard let handle = libraryHandle else {
            throw Unavailable(detail: "missing libhdf5 dylib")
        }
        func symbol<T>(_ name: String) throws -> T {
            guard let pointer = dlsym(handle, name) else { throw Unavailable(detail: name) }
            return unsafeBitCast(pointer, to: T.self)
        }
        let initialize: @convention(c) () -> Int32 = try symbol("H5open")
        guard initialize() >= 0 else { throw Unavailable(detail: "H5open") }
        func native(_ name: String) throws -> ID {
            let pointer: UnsafePointer<ID> = try symbol("H5T_NATIVE_\(name)_g")
            guard pointer.pointee >= 0 else { throw Unavailable(detail: name) }
            return pointer.pointee
        }
        uint16 = try native("UINT16")
        uint8 = try native("UINT8")
        float32 = try native("FLOAT")
        fileOpen = try symbol("H5Fopen")
        fileClose = try symbol("H5Fclose")
        groupOpen = try symbol("H5Gopen2")
        groupClose = try symbol("H5Gclose")
        groupCount = try symbol("H5Gget_num_objs")
        groupName = try symbol("H5Gget_objname_by_idx")
        linkExists = try symbol("H5Lexists")
        hasAttribute = try symbol("H5Aexists")
        attrOpen = try symbol("H5Aopen")
        attrClose = try symbol("H5Aclose")
        attrType = try symbol("H5Aget_type")
        attrSpace = try symbol("H5Aget_space")
        attrRead = try symbol("H5Aread")
        spacePoints = try symbol("H5Sget_simple_extent_npoints")
        spaceClose = try symbol("H5Sclose")
        datasetOpen = try symbol("H5Dopen2")
        datasetClose = try symbol("H5Dclose")
        datasetType = try symbol("H5Dget_type")
        datasetSpace = try symbol("H5Dget_space")
        typeSize = try symbol("H5Tget_size")
        typeClass = try symbol("H5Tget_class")
        typeSign = try symbol("H5Tget_sign")
        typeClose = try symbol("H5Tclose")
        isVariableString = try symbol("H5Tis_variable_str")
        rank = try symbol("H5Sget_simple_extent_ndims")
        dimensions = try symbol("H5Sget_simple_extent_dims")
        propertyList = try symbol("H5Dget_create_plist")
        propertyClose = try symbol("H5Pclose")
        layout = try symbol("H5Pget_layout")
        chunks = try symbol("H5Pget_chunk")
        createSpace = try symbol("H5Screate_simple")
        select = try symbol("H5Sselect_hyperslab")
        read = try symbol("H5Dread")
    }

    func attribute(_ group: ID, _ key: String) -> String? {
        guard group >= 0, hasAttribute(group, key) > 0 else { return nil }
        let attr = attrOpen(group, key, 0)
        guard attr >= 0 else { return nil }
        defer { _ = attrClose(attr) }
        let type = attrType(attr)
        guard type >= 0 else { return nil }
        defer { _ = typeClose(type) }
        let space = attrSpace(attr)
        guard space >= 0 else { return nil }
        defer { _ = spaceClose(space) }
        let points = spacePoints(space), size = typeSize(type)
        guard typeClass(type) == 3, isVariableString(type) == 0,
              points > 0, size > 0, points <= 1_048_576 / size else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(points) * size)
        guard attrRead(attr, type, &bytes) >= 0 else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return text.isEmpty ? nil : text
    }

    func indices(_ file: ID, path: String, prefix: String) -> [Int] {
        let group = groupOpen(file, path, 0)
        guard group >= 0 else { return [] }
        defer { _ = groupClose(group) }
        var count: UInt64 = 0
        guard groupCount(group, &count) >= 0, count < 1_000_000 else { return [] }
        var bytes = [CChar](repeating: 0, count: 128)
        var result = [Int]()
        for i in 0..<count {
            let n = groupName(group, i, &bytes, bytes.count)
            guard n > 0, n < bytes.count else { continue }
            let name = String(decoding: bytes.prefix(n).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if name.hasPrefix(prefix), let value = Int(name.dropFirst(prefix.count)), value >= 0 { result.append(value) }
        }
        return result.sorted()
    }
}
