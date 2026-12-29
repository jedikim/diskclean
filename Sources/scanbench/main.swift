import DiskCleanCore
import Foundation

// Scans without a window. Deletes nothing.
setvbuf(stdout, nil, _IOLBF, 0)
let fda = Permissions.hasFullDiskAccess()
var options = Permissions.scanOptions(fullDiskAccess: fda)
if let t = Int(ProcessInfo.processInfo.environment["THREADS"] ?? "") { options.threads = t }
let scanner = DiskScanner(options: options)
let limit = Double(ProcessInfo.processInfo.environment["LIMIT"] ?? "") ?? 100
DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
    print("Time limit: \(scanner.progress)")
    scanner.cancel()
}
let result = CommandLine.arguments.count > 1
    ? scanner.scan(path: CommandLine.arguments[1]) : scanner.scanStartupDisk()
guard let result else { print("Scan cancelled"); exit(1) }
let space = VolumeSpace.startupDisk()
print("Full Disk Access: \(fda)")
print(String(format: "%.1f s, %llu files, %llu folders, %@ in total", result.finishedAt.timeIntervalSince(result.startedAt),
             result.files, result.directories, result.root.size.sizeText))
print("Disk used \(space.used.sizeText), free \(space.free.sizeText), unreadable \(result.deniedCount), needs permission \(result.skippedForPermission.count)")
var nodes = 0
result.root.walk { _ in nodes += 1; return true }
var usage = rusage()
getrusage(RUSAGE_SELF, &usage)
print("Nodes kept \(nodes), peak memory \(UInt64(usage.ru_maxrss).sizeText)")
let started = Date()
let safety = SafetyGuard()
let candidates = Classifier().candidates(in: result.root).filter { $0.node.bundled != nil || safety.isMovable(path: $0.path, inode: $0.node.inode) }
print(String(format: "%d recommendations, judged in %.2f s", candidates.count, Date().timeIntervalSince(started)))
for category in CleanCategory.allCases {
    let group = candidates.filter { $0.verdict.category == category }
    guard !group.isEmpty else { continue }
    print("== \(category.label): \(group.count) items, \(group.reduce(UInt64(0)) { $0 + $1.node.size }.sizeText)")
    for c in group.prefix(category == .review ? 45 : 32) { print("  \(c.node.size.sizeText)  \(c.path)  [\(c.verdict.ruleID)] \(c.verdict.reason)") }
}
