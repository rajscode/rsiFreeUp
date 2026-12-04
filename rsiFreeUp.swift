// SPDX-License-Identifier: MIT
// rsiFreeUp — minimal CacheDelete proof of concept.
// Based on MacSpace's research (1architect) and Spare's CacheDelete.swift
// (opyuii). See README.md and LICENSE for upstream credits and terms.
import Foundation
import CoreFoundation
#if os(macOS)
import Darwin
#else
import Glibc
#endif

private let volume = "/System/Volumes/Data"
private let target = "com.apple.fspurgeable_data"
private let urgency = 3
private let version = "0.1.0"

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func bytes(_ value: Any?) -> Int64? {
    guard let n = value as? NSNumber,
          CFGetTypeID(n) == CFNumberGetTypeID(),
          let count = Int64(n.stringValue), count >= 0 else { return nil }
    return count
}

private func size(_ n: Int64) -> String {
    String(format: "%.3f GB (%lld bytes)", Double(n) / 1_000_000_000, n)
}

// Fail closed on errors, unexpected volume or malformed service values.
private func itemize(_ reply: [String: Any]) throws -> [String: Int64] {
    if let error = reply["CACHE_DELETE_ERROR"] { throw Failure("CacheDelete error: \(error)") }
    guard reply["CACHE_DELETE_VOLUME"] as? String == volume else {
        throw Failure("Missing or unexpected response volume.")
    }
    var items: [String: Int64] = [:]
    for (key, value) in reply where !key.hasPrefix("CACHE_DELETE_") {
        guard let n = bytes(value) else { throw Failure("Invalid byte count for \(key).") }
        items[key] = n
    }
    return items
}

private func filteredEstimate(_ reply: [String: Any]) throws -> Int64 {
    let items = try itemize(reply)
    guard items.count == 1, let n = items[target] else {
        throw Failure("Service filter not verified; no purge submitted.")
    }
    return n
}

// Pure tests: no framework loading, file changes or system cleanup.
private func selfTest() throws {
    let good: [String: Any] = ["CACHE_DELETE_VOLUME": volume, target: Int64(123)]
    guard try filteredEstimate(good) == 123,
          try filteredEstimate(["CACHE_DELETE_VOLUME": volume, target: 0]) == 0 else {
        throw Failure("Valid filter test failed.")
    }
    let bad: [[String: Any]] = [
        ["CACHE_DELETE_VOLUME": volume, target: 123, "com.apple.TMCacheDelete": 0],
        ["CACHE_DELETE_VOLUME": volume],
        ["CACHE_DELETE_VOLUME": "/", target: 123],
        [target: 123],
        ["CACHE_DELETE_VOLUME": volume, target: true],
        ["CACHE_DELETE_VOLUME": volume, target: -1],
        ["CACHE_DELETE_VOLUME": volume, target: 1.5],
        ["CACHE_DELETE_VOLUME": volume, target: "123"],
        ["CACHE_DELETE_VOLUME": volume, target: 123, "CACHE_DELETE_ERROR": 1]
    ]
    for reply in bad {
        if (try? filteredEstimate(reply)) != nil { throw Failure("Unsafe reply accepted: \(reply)") }
    }
    print("Self-test passed (11 cases; no private API calls).")
}

#if os(macOS)
private typealias Query = @convention(c) (CFDictionary) -> Unmanaged<CFDictionary>?
private typealias Callback = @convention(block) (CFDictionary?) -> Void
private typealias Purge = @convention(c) (CFDictionary, Callback) -> UnsafeRawPointer?

private struct CacheDelete {
    let handle: UnsafeMutableRawPointer
    let query: Query

    init() throws {
        guard let h = dlopen("/System/Library/PrivateFrameworks/CacheDelete.framework/CacheDelete", RTLD_NOW),
              let q = dlsym(h, "CacheDeleteCopyItemizedPurgeableSpaceWithInfo") else {
            throw Failure("CacheDelete query unavailable on this macOS build.")
        }
        handle = h
        query = unsafeBitCast(q, to: Query.self)
        // Keep the framework loaded for the lifetime of the disposable worker.
    }

    func estimate(filtered: Bool = false) throws -> [String: Any] {
        var info: [String: Any] = ["CACHE_DELETE_VOLUME": volume,
                                  "CACHE_DELETE_URGENCY_LIMIT": urgency,
                                  "CACHE_DELETE_NO_CACHE": true]
        if filtered { info["CACHE_DELETE_SERVICES"] = [target] }
        guard let answer = query(info as CFDictionary)?.takeRetainedValue() as? [String: Any] else {
            throw Failure("No usable CacheDelete query response.")
        }
        return answer
    }
}

private func capacity() throws -> (total: Int64, free: Int64) {
    let r = try URL(fileURLWithPath: volume).resourceValues(forKeys: [
        .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsLocalKey,
        .volumeIsReadOnlyKey, .volumeURLKey
    ])
    guard r.volumeIsLocal == true, r.volumeIsReadOnly == false,
          r.volume?.standardizedFileURL.path == volume,
          let t = r.volumeTotalCapacity, let f = r.volumeAvailableCapacity,
          t > 0, f >= 0, f <= t else {
        throw Failure("Cannot verify writable local Data volume and capacity.")
    }
    return (Int64(t), Int64(f))
}

private func inspect() throws {
    let api = try CacheDelete()
    let reply = try api.estimate()
    let items = try itemize(reply)
    let c = try capacity()
    guard let total = bytes(reply["CACHE_DELETE_TOTAL_AVAILABLE"]), !items.isEmpty else {
        throw Failure("Missing total or itemized estimate.")
    }
    print("rsiFreeUp \(version) — fresh estimate, urgency \(urgency)")
    print("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Volume: \(volume)")
    print("Capacity:             \(size(c.total))")
    print("Free (Foundation):    \(size(c.free))")
    print("Purgeable (all):      \(size(total))")
    if let n = items[target] { print("Reclaim candidate:    \(size(n))") }
    else { print("Reclaim candidate:    unavailable") }
    print("\nNonzero service estimates (only * is a reclaim target):")
    for (key, n) in items.sorted(by: { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }) where n > 0 {
        print("\(key == target ? "*" : " ") \(key): \(size(n))")
    }
    print("\nInspection only. No purge requested.")
}

// The private callback can arrive asynchronously or from another thread.
private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: [String: Any]?
    private var received = false
    func store(_ value: [String: Any]?) {
        lock.lock(); defer { lock.unlock() }
        if !received { reply = value; received = true }
    }
    func get() -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }; return reply
    }
}

private func reclaim() throws {
    guard getuid() != 0, geteuid() != 0 else { throw Failure("Do not use sudo.") }
    let api = try CacheDelete()
    // Verify the exact service filter immediately before mutation.
    let expected = try filteredEstimate(api.estimate(filtered: true))
    guard expected > 0 else { print("Nothing eligible now. No purge requested."); return }
    guard let p = dlsym(api.handle, "CacheDeletePurgeSpaceWithInfoSync") else {
        throw Failure("Purge symbol unavailable. No purge requested.")
    }
    let purge = unsafeBitCast(p, to: Purge.self)
    let before = try capacity()
    let info: [String: Any] = ["CACHE_DELETE_VOLUME": volume,
                              "CACHE_DELETE_URGENCY": urgency,
                              "CACHE_DELETE_AMOUNT": before.total,
                              "CACHE_DELETE_SERVICES": [target],
                              "CACHE_DELETE_QUERY_AFTER_PURGE": true]
    let box = ReplyBox()
    let done = DispatchSemaphore(value: 0)
    // Stored block, as required by Spare's findings; keep it alive while waiting.
    let callback: Callback = { response in
        box.store((response as NSDictionary?) as? [String: Any])
        done.signal()
    }
    defer { withExtendedLifetime(callback) {} }
    print("Submitting one request; current estimate \(size(expected)).")
    print("Free before: \(size(before.free))")
    fflush(nil)
    _ = purge(info as CFDictionary, callback)
    let deadline = DispatchTime.now() + .seconds(600)
    while done.wait(timeout: .now()) == .timedOut {
        if DispatchTime.now() >= deadline {
            throw Failure("Purge callback timed out; macOS may still be working. Do not retry blindly.")
        }
        _ = CFRunLoopRunInMode(.defaultMode, 0.05, true)
    }
    guard let reply = box.get() else { throw Failure("Empty purge reply; outcome unknown. Do not retry blindly.") }
    if let error = reply["CACHE_DELETE_ERROR"] { throw Failure("Purge error: \(error). Outcome may be partial.") }
    if let returnedVolume = reply["CACHE_DELETE_VOLUME"], returnedVolume as? String != volume {
        throw Failure("Unexpected purge response volume; outcome unknown.")
    }
    if let reported = bytes(reply["CACHE_DELETE_AMOUNT"]) {
        print("Service-reported reclaimed: \(size(reported))")
    } else { print("Service-reported reclaimed: unavailable") }
    // Sample again after a short settling interval; don't replace a measured delta
    // with the service's reported count or claim causation from the net change.
    Thread.sleep(forTimeInterval: 2)
    let after = try capacity()
    print("Free after:  \(size(after.free))")
    print("Observed net free-space change: \(size(after.free - before.free))")
    do {
        let remaining = try filteredEstimate(api.estimate(filtered: true))
        print("Remaining target estimate: \(size(remaining))")
    } catch { print("Remaining target estimate unavailable: \(error)") }
    print("Finished one request. No automatic retry or urgency escalation.")
}

// The public entry point supervises a child so private ABI crashes do not
// take down the supervisor. Timeout covers the worker, including the API call.
private func supervise(_ mode: String) throws -> Int32 {
    guard let exe = Bundle.main.executableURL else { throw Failure("Cannot locate own executable.") }
    let child = Process()
    child.executableURL = exe
    child.arguments = mode == "--worker-reclaim" ? [mode, "--confirmed"] : [mode]
    child.standardInput = FileHandle.standardInput
    child.standardOutput = FileHandle.standardOutput
    child.standardError = FileHandle.standardError
    try child.run()
    let deadline = DispatchTime.now() + .seconds(mode == "--worker-reclaim" ? 900 : 120)
    while child.isRunning && DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.1) }
    if child.isRunning {
        child.terminate()
        Thread.sleep(forTimeInterval: 1)
        if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
        throw Failure("Worker timed out. If a purge was submitted, macOS may still be working; inspect before retrying.")
    }
    child.waitUntilExit()
    if child.terminationReason != .exit {
        throw Failure("Private API worker terminated (signal \(child.terminationStatus)). Outcome may be unknown; do not retry blindly.")
    }
    if mode == "--worker-reclaim" && child.terminationStatus != 0 {
        print("If a purge was submitted, inspect storage before considering another request.")
    }
    return child.terminationStatus
}
#endif

private func main() throws -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--help"] || args == ["-h"] {
        print("rsiFreeUp \(version)\nUsage: rsiFreeUp [--inspect | --reclaim | --self-test | --version]\nDefault: read-only inspection. Reclaim: one confirmed urgency-3 filesystem purge.")
        return 0
    }
    if args == ["--version"] { print(version); return 0 }
    if args == ["--self-test"] { try selfTest(); return 0 }
    #if os(macOS)
    switch args {
    case [], ["--inspect"]: return try supervise("--worker-inspect")
    case ["--reclaim"]:
        guard getuid() != 0, geteuid() != 0, isatty(STDIN_FILENO) == 1 else {
            throw Failure("Reclaim requires a normal user and interactive Terminal; do not use sudo.")
        }
        let status = try supervise("--worker-inspect")
        guard status == 0 else { return status }
        print("Target: \(target), urgency \(urgency), \(volume)")
        print("macOS chooses which app-marked purgeable files to remove; some may need downloading again.")
        print("Private API, not risk-free. Keep a current backup.")
        print("Type RECLAIM to submit one service-wide purge: ", terminator: "")
        fflush(nil)
        guard readLine() == "RECLAIM" else { print("Cancelled. No purge requested."); return 0 }
        return try supervise("--worker-reclaim")
    case ["--worker-inspect"]: try inspect(); return 0
    case ["--worker-reclaim", "--confirmed"]: try reclaim(); return 0
    default: throw Failure("Unknown arguments. Use --help.")
    }
    #else
    throw Failure("CacheDelete requires macOS; only --self-test, --help and --version are available here.")
    #endif
}

do { exit(try main()) }
catch {
    FileHandle.standardError.write(Data("rsiFreeUp: \(error)\n".utf8))
    exit(1)
}
