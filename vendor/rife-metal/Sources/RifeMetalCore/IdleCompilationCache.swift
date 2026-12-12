import Foundation
import Metal
import MetalPerformanceShadersGraph

/// Single idle entry, transferred out on checkout. Active owners never share a
/// value. The lock covers bookkeeping only, never compilation or GPU execution.
final class IdleCompilationCache<Key: Hashable & Sendable, Value: AnyObject>: @unchecked Sendable {
    private struct Entry {
        let key: Key
        let value: Value
        let expiry: TimeInterval
        let id: UInt64
    }
    private let lock = NSLock()
    private var entry: Entry?
    private var generation: UInt64 = 0
    private var sequence: UInt64 = 0
    private var pressured = false
    private let lifetime: TimeInterval
    private let pressure: DispatchSourceMemoryPressure

    init(lifetime: TimeInterval = 5) {
        self.lifetime = lifetime
        pressure = DispatchSource.makeMemoryPressureSource(eventMask:[.normal,.warning,.critical], queue:.global(qos:.utility))
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            self.setPressure(self.pressure.data != DispatchSource.MemoryPressureEvent.normal.rawValue)
        }
        pressure.resume()
    }
    deinit { pressure.cancel() }

    func take(_ key: Key) -> (value: Value?, ticket: UInt64) {
        lock.lock()
        let retired = entry
        entry = nil
        let value = !pressured && retired?.key == key &&
            (retired?.expiry ?? 0) > ProcessInfo.processInfo.systemUptime ? retired?.value : nil
        let ticket = generation
        lock.unlock()
        withExtendedLifetime(retired) {}
        return (value, ticket)
    }

    func put(_ value: Value, key: Key, ticket: UInt64) {
        lock.lock()
        guard !pressured, ticket == generation else { lock.unlock(); return }
        let retired = entry
        sequence &+= 1
        let id = sequence
        entry = Entry(key:key, value:value, expiry:ProcessInfo.processInfo.systemUptime+lifetime, id:id)
        lock.unlock()
        withExtendedLifetime(retired) {}
        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now()+lifetime) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let expired = self.entry?.id == id ? self.entry : nil
            if expired != nil { self.entry = nil }
            self.lock.unlock()
            withExtendedLifetime(expired) {}
        }
    }

    func purge() { invalidate(pressure: nil) }
    func setPressure(_ value: Bool) { invalidate(pressure: value) }
    private func invalidate(pressure: Bool?) {
        lock.lock()
        let retired = entry
        entry = nil
        generation &+= 1 // Old active owners must not refill a purged cache.
        if let pressure { pressured = pressure }
        lock.unlock()
        withExtendedLifetime(retired) {}
    }
}

struct IFNetCompilationKey: Hashable {
    static func accepts(width: Int, height: Int, modelBytes: Int) -> Bool {
        width > 0 && height > 0 && width <= (512 * 288) / height &&
            modelBytes > 0 && modelBytes <= 16 * 1024 * 1024
    }
    let device: ObjectIdentifier
    let modelDigest: String
    let width: Int
    let height: Int
    let scale: Double
    let disableAutoLayout: Bool
}

struct IFNetCompiledStage {
    let executable: MPSGraphExecutable
    let feedIndices: [Int]
}

/// Compiled code/constants only: no command queue, frames, tensor data, texture
/// cache or BufferPool. Executables stay exclusively owned until graph teardown.
final class IFNetCompiledProgram {
    static let cache = IdleCompilationCache<IFNetCompilationKey, IFNetCompiledProgram>()
    let device: MTLDevice // Keep device identity valid while cached.
    let encoder: MPSGraphExecutable
    let stages: [IFNetCompiledStage]
    let flow: MPSGraphExecutable
    let mask: MPSGraphExecutable?
    init(device: MTLDevice, encoder: MPSGraphExecutable, stages: [IFNetCompiledStage],
         flow: MPSGraphExecutable, mask: MPSGraphExecutable?) {
        self.device=device; self.encoder=encoder; self.stages=stages; self.flow=flow; self.mask=mask
    }
}

/// Persistent `.mpsgraphpackage` disk cache for compiled IFNet programs.
/// Eliminates multi-second MPSGraph recompilation on cold launch across all resolutions.
enum IFNetDiskCache {
    struct DiskKey {
        let deviceID: UInt64
        let modelDigest: String
        let width: Int
        let height: Int
        let scale: Double
        let scaleList: [Int]
        let replacesStageMask: Bool
        let disableAutoLayout: Bool
    }

    private struct Manifest: Codable {
        let version: Int
        let stageFeedIndices: [[Int]]
        let hasMask: Bool
    }

    private static let manifestVersion = 2
    private static let maxDiskPrograms = 8
    private static let diskQueue = DispatchQueue(label: "org.iive.rife.diskcache", qos: .utility)

    private static var cacheDirectory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let bundleID = Bundle.main.bundleIdentifier ?? "com.lumaplayer.app"
        return caches.appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("mpsgraph", isDirectory: true)
            .appendingPathComponent("rife", isDirectory: true)
    }

    private static func programDirectory(for key: DiskKey) -> URL? {
        guard let dir = cacheDirectory else { return nil }
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osTag = "\(osVer.majorVersion)_\(osVer.minorVersion)_\(osVer.patchVersion)"
        let digestPrefix = String(key.modelDigest.prefix(12))
        let scaleTag = Int((key.scale * 100.0).rounded())
        let scalesJoined = key.scaleList.map(String.init).joined(separator: "-")
        let flags = "rm\(key.replacesStageMask ? 1 : 0)_al\(key.disableAutoLayout ? 0 : 1)"
        let name = "rife_\(key.width)x\(key.height)_s\(scaleTag)_sl\(scalesJoined)_\(flags)_dev\(key.deviceID)_os\(osTag)_\(digestPrefix)_v\(manifestVersion)"
        return dir.appendingPathComponent(name, isDirectory: true)
    }

    private static func pruneIfNeeded() {
        guard let dir = cacheDirectory else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let entries = urls.filter { url in
            url.lastPathComponent.hasPrefix("rife_") && !url.lastPathComponent.hasSuffix(".tmp")
        }
        guard entries.count > maxDiskPrograms else { return }
        let sorted = entries.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
        for old in sorted.prefix(entries.count - maxDiskPrograms) {
            try? fm.removeItem(at: old)
        }
    }

    static func load(key: DiskKey, device: MTLDevice, descriptor: MPSGraphCompilationDescriptor) -> IFNetCompiledProgram? {
        guard #available(macOS 14.0, *),
              let progDir = programDirectory(for: key) else { return nil }
        let fm = FileManager.default
        let manifestURL = progDir.appendingPathComponent("manifest.json")
        guard fm.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.version == manifestVersion,
              manifest.stageFeedIndices.count == key.scaleList.count,
              manifest.hasMask == !key.replacesStageMask else {
            return nil
        }

        let encURL = progDir.appendingPathComponent("encoder.mpsgraphpackage", isDirectory: true)
        let flowURL = progDir.appendingPathComponent("addFlow.mpsgraphpackage", isDirectory: true)
        guard fm.fileExists(atPath: encURL.path), fm.fileExists(atPath: flowURL.path) else { return nil }
        let encoder = MPSGraphExecutable(package: encURL, descriptor: descriptor)
        let flow = MPSGraphExecutable(package: flowURL, descriptor: descriptor)

        var stages: [IFNetCompiledStage] = []
        stages.reserveCapacity(key.scaleList.count)
        for i in 0..<key.scaleList.count {
            let stageURL = progDir.appendingPathComponent("stage_\(i).mpsgraphpackage", isDirectory: true)
            guard fm.fileExists(atPath: stageURL.path) else { return nil }
            let stageExec = MPSGraphExecutable(package: stageURL, descriptor: descriptor)
            stages.append(IFNetCompiledStage(executable: stageExec, feedIndices: manifest.stageFeedIndices[i]))
        }

        var mask: MPSGraphExecutable? = nil
        if manifest.hasMask {
            let maskURL = progDir.appendingPathComponent("addMask.mpsgraphpackage", isDirectory: true)
            guard fm.fileExists(atPath: maskURL.path) else { return nil }
            mask = MPSGraphExecutable(package: maskURL, descriptor: descriptor)
        }

        // Touch directory mtime for LRU pruning.
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: progDir.path)
        return IFNetCompiledProgram(device: device, encoder: encoder, stages: stages, flow: flow, mask: mask)
    }

    /// Serializes compiled executables before any inference/probe encoding runs on them
    /// (`MPSGraphExecutable` is single-owner and must not serialize concurrently with `encode(to:)`),
    /// then prunes older entries asynchronously on `diskQueue`.
    static func save(program: IFNetCompiledProgram, key: DiskKey) {
        guard #available(macOS 14.0, *),
              let rootDir = cacheDirectory,
              let finalDir = programDirectory(for: key) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: finalDir.path) else { return }
        let manifest = Manifest(
            version: manifestVersion,
            stageFeedIndices: program.stages.map(\.feedIndices),
            hasMask: program.mask != nil
        )
        let tmpDir = rootDir.appendingPathComponent(finalDir.lastPathComponent + ".\(UUID().uuidString.prefix(8)).tmp", isDirectory: true)
        do {
            try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let serDesc = MPSGraphExecutableSerializationDescriptor()
            serDesc.append = false
            program.encoder.serialize(package: tmpDir.appendingPathComponent("encoder.mpsgraphpackage", isDirectory: true), descriptor: serDesc)
            for (i, stage) in program.stages.enumerated() {
                stage.executable.serialize(package: tmpDir.appendingPathComponent("stage_\(i).mpsgraphpackage", isDirectory: true), descriptor: serDesc)
            }
            program.flow.serialize(package: tmpDir.appendingPathComponent("addFlow.mpsgraphpackage", isDirectory: true), descriptor: serDesc)
            if let mask = program.mask {
                mask.serialize(package: tmpDir.appendingPathComponent("addMask.mpsgraphpackage", isDirectory: true), descriptor: serDesc)
            }
            let manifestData = try JSONEncoder().encode(manifest)
            try manifestData.write(to: tmpDir.appendingPathComponent("manifest.json"), options: .atomic)
            if !fm.fileExists(atPath: finalDir.path) {
                try fm.moveItem(at: tmpDir, to: finalDir)
            } else {
                try? fm.removeItem(at: tmpDir)
            }
            diskQueue.async { pruneIfNeeded() }
        } catch {
            try? fm.removeItem(at: tmpDir)
        }
    }
}
