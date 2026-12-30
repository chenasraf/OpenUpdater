//
//  Installer.swift
//  OpenUpdater
//
//  Created by Chen Asraf on 21/06/2026.
//

import Foundation

enum ArchiveFormat: String {
  case dmg
  case zip
  case pkg
  case tar  // .tar and compressed tarballs (.tar.gz/.tgz/.tar.xz/.tar.bz2)

  /// Infer from a filename/URL extension (e.g. an appcast enclosure URL).
  init?(inferringFrom url: URL) {
    // Tarballs use a compound extension (.tar.gz, .tgz); `pathExtension` only sees the
    // final component, so match the whole filename for those.
    let name = url.lastPathComponent.lowercased()
    if name.hasSuffix(".tar") || name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz")
      || name.hasSuffix(".tar.xz") || name.hasSuffix(".tar.bz2")
    {
      self = .tar
      return
    }
    switch url.pathExtension.lowercased() {
    case "dmg": self = .dmg
    case "zip": self = .zip
    case "pkg", "mpkg": self = .pkg
    default: return nil
    }
  }
}

enum InstallError: Error, CustomStringConvertible {
  case unsupportedFormat(String)
  case downloadFailed(Int)
  case noAppInArchive
  case bundleIDMismatch(expected: [String], found: String?)
  case toolFailed(String, String)
  case notWritable(URL)
  case installerFailed(String)
  case notAnArchive
  case developerMismatch(expected: String, found: String?)

  var description: String {
    switch self {
    case .unsupportedFormat(let f): return "Can't install \(f) archives yet"
    case .downloadFailed(let code): return "Download failed (HTTP \(code))"
    case .noAppInArchive: return "No app found in the download"
    case .notAnArchive: return "The download wasn't a valid archive (got a web page?)"
    case .bundleIDMismatch(let expected, let found):
      return
        "Downloaded app is \(found ?? "unknown"), expected \(expected.joined(separator: " or "))"
    case .toolFailed(let tool, _): return "\(tool) failed"
    case .notWritable(let url): return "No permission to replace \(url.lastPathComponent)"
    case .developerMismatch(let expected, let found):
      return
        "The download is signed by \(found.map { "developer \($0)" } ?? "no developer"), "
        + "not \(expected) like the installed app. Update it manually from the developer's site."
    case .installerFailed(let message):
      let lower = message.lowercased()
      if lower.contains("-128") || lower.contains("cancel") { return "Installation was cancelled" }
      return "The installer failed"
    }
  }
}

/// Downloads an app update and installs it in place. Decoupled from the app model:
/// callers pass primitives so this can be exercised in isolation.
///
/// Not sandbox-safe — requires writing to the app's directory and running
/// `hdiutil`/`ditto`, which is why the app ships without the App Sandbox.
///
/// `nonisolated` is REQUIRED: the project defaults to `@MainActor` isolation, so
/// without this the heavy `hdiutil`/`ditto` copies (and the blocking subprocess
/// waits) would hop back to the main thread inside `Task.detached` and freeze the
/// UI on large apps.
nonisolated enum Installer {
  /// Download the archive to a temporary file, reporting fractional progress
  /// (0…1) as bytes arrive. The temp file keeps the source URL's extension —
  /// dmg/zip are content-sniffed, but `installer` needs a `.pkg` path.
  static func download(_ url: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws
    -> URL
  {
    let delegate = DownloadDelegate(onProgress: onProgress)
    let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
    delegate.session = session
    var request = URLRequest(url: secureURL(url))
    // Private-repo release assets only download through the API, authenticated.
    if GitHubReleaseSource.isAssetAPIURL(url), let token = GitHubToken.load() {
      request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
      request.setValue(AppBranding.title, forHTTPHeaderField: "User-Agent")
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    let task = session.downloadTask(with: request)
    // Cancelling the install Task aborts the download (resumes with URLError.cancelled).
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.continuation = continuation
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }

  /// ATS refuses plain-HTTP loads, yet some feeds still advertise `http://`
  /// download URLs for hosts that serve the same file over HTTPS (e.g. VLC's
  /// appcast). Upgrading the scheme is the only way those downloads can succeed.
  static func secureURL(_ url: URL) -> URL {
    guard url.scheme?.lowercased() == "http",
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return url }
    components.scheme = "https"
    return components.url ?? url
  }

  /// Run a downloaded `.pkg` through the system installer. This needs admin
  /// rights, so it's run via an authorization prompt — the password dialog is the
  /// user's consent (a package can run arbitrary install scripts). The temp file
  /// has a UUID name, so the path is safe to embed in the AppleScript/shell.
  static func installPkg(_ pkg: URL) throws {
    let shellCommand = "/usr/sbin/installer -pkg '\(pkg.path)' -target /"
    let appleScript = "do shell script \"\(shellCommand)\" with administrator privileges"
    do {
      try run("/usr/bin/osascript", ["-e", appleScript])
    } catch InstallError.toolFailed(_, let output) {
      throw InstallError.installerFailed(output)
    }
  }

  /// Refuse an update that isn't validly signed by the installed app's developer. A
  /// recipe only names a URL, so a wrong or hijacked one (a fork, a lapsed bucket) can
  /// serve any app carrying the right bundle id; the team id is what the recipe can't
  /// forge. An installed app with no team id (unsigned or ad-hoc) has nothing to pin.
  static func verifyDeveloper(of newApp: URL, replacing installed: URL) throws {
    guard let expected = teamIdentifier(installed) else { return }
    let found = signatureIsValid(newApp) ? teamIdentifier(newApp) : nil
    guard found == expected else {
      throw InstallError.developerMismatch(expected: expected, found: found)
    }
  }

  /// `verifyDeveloper` for a `.pkg`, which runs as root, so it matters even more: the
  /// package must carry a trusted signature from the installed app's team.
  static func verifyDeveloper(ofPackage pkg: URL, replacing installed: URL) throws {
    guard let expected = teamIdentifier(installed) else { return }
    let found = packageTeamIdentifier(pkg)
    guard found == expected else {
      throw InstallError.developerMismatch(expected: expected, found: found)
    }
  }

  /// Strip the quarantine flag IFF the new app is validly signed by the same
  /// team as the installed app — i.e. a trusted same-developer update, so it
  /// launches without a Gatekeeper prompt. Anything else keeps quarantine so
  /// Gatekeeper vets it on first launch (this never bypasses security).
  static func clearQuarantineIfTrusted(_ newApp: URL, installedAppForTrust installed: URL) {
    guard signatureIsValid(newApp) else { return }
    guard let team = teamIdentifier(newApp), team == teamIdentifier(installed) else { return }
    _ = try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])
  }

  /// Extract `archive` and return the contained `.app`, verifying it's the app we
  /// expect. Matches on bundle id — `acceptedBundleIDs` holds the installed app's id
  /// first, plus any ids its recipe declares as the same app under another name; if the
  /// download has none (some Qt builds, e.g. Converseen, ship an empty
  /// `CFBundleIdentifier`), falls back to matching the app's name (case-insensitive)
  /// against the installed one. The returned app lives in a fresh temp directory.
  static func extractApp(
    from archive: URL, format: ArchiveFormat, acceptedBundleIDs: [String], expectedName: String
  ) throws -> URL {
    // A misconfigured recipe can yield an HTML landing page instead of the binary;
    // fail clearly here rather than as a cryptic "hdiutil/ditto failed".
    if looksLikeHTML(archive) { throw InstallError.notAnArchive }

    let work = try makeTempDir()
    var extracted = false
    defer { if !extracted { try? FileManager.default.removeItem(at: work) } }
    let app: URL
    switch format {
    case .zip:
      try run("/usr/bin/ditto", ["-x", "-k", archive.path, work.path])
      // GitHub Actions artifacts are always zipped, so projects that publish them as
      // release assets (mpv) wrap a tarball inside — the tar keeps the bundle's
      // permissions and symlinks intact. Unpack that inner tarball in place.
      if (try? locateApp(in: work)) == nil, let tarball = try lonelyTarball(in: work) {
        try run("/usr/bin/tar", ["-xf", tarball.path, "-C", work.path])
      }
      app = try locateApp(in: work)
    case .tar:
      // bsdtar detects gzip/xz/bzip2 from the content, so `-xf` covers every tarball
      // regardless of the temp file's extension.
      try run("/usr/bin/tar", ["-xf", archive.path, "-C", work.path])
      app = try locateApp(in: work)
    case .dmg:
      app = try extractFromDMG(archive, into: work)
    case .pkg:
      throw InstallError.unsupportedFormat("pkg")
    }

    if let foundID = bundleID(of: app), !foundID.isEmpty {
      guard acceptedBundleIDs.contains(foundID) else {
        throw InstallError.bundleIDMismatch(expected: acceptedBundleIDs, found: foundID)
      }
    } else {
      let foundName = app.deletingPathExtension().lastPathComponent
      guard foundName.compare(expectedName, options: .caseInsensitive) == .orderedSame else {
        throw InstallError.bundleIDMismatch(
          expected: acceptedBundleIDs, found: "\(foundName) (no bundle id)")
      }
    }
    extracted = true
    return app
  }

  /// Replace the app at `destination` with `newApp`, sending the old one to the
  /// Trash. Uses `replaceItemAt` for an in-place, same-volume swap.
  static func replaceApp(at destination: URL, with newApp: URL) throws {
    let directory = destination.deletingLastPathComponent()
    // Replacing needs write access to both the containing directory and the existing
    // bundle — some apps (e.g. Google Chrome, left root-owned by Keystone) sit in a
    // writable /Applications but are themselves owned by another user.
    let existing = FileManager.default.fileExists(atPath: destination.path)
    guard FileManager.default.isWritableFile(atPath: directory.path),
      !existing || FileManager.default.isWritableFile(atPath: destination.path)
    else {
      throw InstallError.notWritable(destination)
    }

    // Stage a copy next to the destination (same volume) so the swap is atomic.
    let staged = directory.appendingPathComponent(".\(destination.lastPathComponent).incoming")
    try? FileManager.default.removeItem(at: staged)
    try FileManager.default.copyItem(at: newApp, to: staged)

    do {
      _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
    } catch {
      // replaceItemAt moves the original aside; if the destination is missing
      // (fresh install), fall back to a plain move.
      try? FileManager.default.removeItem(at: staged)
      // Surface permission failures as `.notWritable` so the caller can retry the
      // swap through the privileged helper instead of treating it as fatal.
      if isPermissionDenied(error) { throw InstallError.notWritable(destination) }
      throw error
    }
  }

  /// Replace the app at `destination` with `newApp` using an admin authorization
  /// prompt — the fallback when the location isn't user-writable and the root helper
  /// isn't installed. The `do shell script … with administrator privileges` prompt
  /// routes through macOS Authorization Services, which is exactly what endpoint
  /// privilege-management tools (e.g. BeyondTrust) can intercept and elevate per
  /// policy — so a managed standard user can update apps without local admin, and
  /// without approving the system daemon.
  ///
  /// Staged via `ditto` to a sibling `.incoming` path, then swapped with `mv`, so a
  /// failed copy can't leave the destination half-written. Paths are single-quoted
  /// with embedded quotes escaped, since this string is executed as root.
  static func replaceAppWithAuthorization(at destination: URL, with newApp: URL) throws {
    let directory = destination.deletingLastPathComponent()
    let staged = directory.appendingPathComponent(".\(destination.lastPathComponent).incoming")
    let dest = shellQuote(destination.path)
    let src = shellQuote(newApp.path)
    let tmp = shellQuote(staged.path)
    // ditto into a staging copy, drop the old bundle, move the staging copy into place.
    let command =
      "/bin/rm -rf \(tmp); "
      + "/usr/bin/ditto \(src) \(tmp) && /bin/rm -rf \(dest) && /bin/mv \(tmp) \(dest)"
    let appleScript =
      "do shell script \"\(escapeForAppleScript(command))\" with administrator privileges"
    do {
      try run("/usr/bin/osascript", ["-e", appleScript])
    } catch InstallError.toolFailed(_, let output) {
      let lower = output.lowercased()
      // User dismissed the auth prompt (or EPM denied it) — surface as not-writable so
      // the caller treats it as "couldn't install" rather than a hard tool crash.
      if lower.contains("-128") || lower.contains("cancel") || lower.contains("not allowed") {
        throw InstallError.notWritable(destination)
      }
      throw InstallError.installerFailed(output)
    }
  }

  /// Wrap a path in single quotes for POSIX `sh`, escaping any embedded single quotes
  /// (`'\''`). Safe to splice into a shell command even for app names with spaces or
  /// apostrophes.
  private static func shellQuote(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// Escape a shell command for embedding inside an AppleScript double-quoted string
  /// (`do shell script "…"`): backslashes first, then double quotes.
  private static func escapeForAppleScript(_ command: String) -> String {
    command
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
  }

  /// Squirrel.Mac apps (Discord, Slack, and most Electron apps) self-update through a
  /// `ShipIt` helper: the app stages a copy of an update and writes a pending request
  /// that, on its next launch, copies that staged bundle over the app in `/Applications`.
  /// After we replace such an app in place, that pending request rolls our update right
  /// back to the staged (now stale) version — exactly the "update, re-scan, same version"
  /// loop. Remove any pending request that targets the app we just installed, along with
  /// the staged bundle it points at, so our update sticks. Matched by the request's
  /// `targetBundleURL` so we never touch another app's pending update.
  static func clearPendingSquirrelUpdate(for installedApp: URL) {
    guard isSquirrelApp(installedApp) else { return }
    let fm = FileManager.default
    let targetPath = installedApp.standardizedFileURL.path

    // Squirrel keeps its state in a per-app directory under Application Support (e.g.
    // Discord's `~/Library/Application Support/discord/`) or Caches.
    let roots =
      fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      + fm.urls(for: .cachesDirectory, in: .userDomainMask)
    for root in roots {
      let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
      for dir in dirs {
        let request = dir.appendingPathComponent("ShipIt_request.json")
        guard let data = try? Data(contentsOf: request),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let targetString = json["targetBundleURL"] as? String,
          URL(string: targetString)?.standardizedFileURL.path == targetPath
        else { continue }
        // Drop the staged bundle this request would have reinstalled (…/app-<version>/).
        if let updateString = json["updateBundleURL"] as? String,
          let staged = URL(string: updateString)?.deletingLastPathComponent(),
          staged.lastPathComponent.hasPrefix("app-")
        {
          try? fm.removeItem(at: staged)
        }
        try? fm.removeItem(at: request)
      }
    }
  }

  /// Whether `app` bundles Squirrel.Mac — the self-update framework most Electron apps
  /// ship (`Contents/Frameworks/Squirrel.framework`).
  private static func isSquirrelApp(_ app: URL) -> Bool {
    FileManager.default.fileExists(
      atPath: app.appendingPathComponent("Contents/Frameworks/Squirrel.framework").path)
  }

  /// Whether `error` (or any error it wraps) is a permission-denied failure —
  /// Cocoa's `NSFileWriteNoPermissionError` or POSIX `EACCES`/`EPERM`.
  private static func isPermissionDenied(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteNoPermissionError {
      return true
    }
    if nsError.domain == NSPOSIXErrorDomain,
      nsError.code == Int(EACCES) || nsError.code == Int(EPERM)
    {
      return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
      return isPermissionDenied(underlying)
    }
    return false
  }

  // MARK: - Helpers

  private static func extractFromDMG(_ dmg: URL, into work: URL) throws -> URL {
    let mount = try makeTempDir().appendingPathComponent("mnt")
    try attachDMG(dmg, at: mount)
    defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

    let sourceApp = try locateApp(in: mount)
    // Copy the app off the read-only image with ditto (preserves signing).
    let dest = work.appendingPathComponent(sourceApp.lastPathComponent)
    try run("/usr/bin/ditto", [sourceApp.path, dest.path])
    return dest
  }

  /// Attach a disk image, auto-accepting any software license agreement (some
  /// dmgs, e.g. Cura and FreeCAD, have an SLA that makes `hdiutil` wait forever for
  /// a "Y" on stdin). We feed it "y" and discard the (potentially large) agreement
  /// text.
  private static func attachDMG(_ dmg: URL, at mount: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = [
      "attach", dmg.path, "-nobrowse", "-readonly", "-noverify", "-noautoopen",
      "-mountpoint", mount.path,
    ]
    // hdiutil shows a long SLA through a pager ($PAGER, default `more`), and the "y"
    // keystrokes never escape it, so the attach hangs until the timeout. Forcing
    // `PAGER=cat` makes hdiutil dump the agreement and read our "y" at the prompt.
    var environment = ProcessInfo.processInfo.environment
    environment["PAGER"] = "cat"
    process.environment = environment
    let input = Pipe()
    let errorPipe = Pipe()
    process.standardInput = input
    process.standardOutput = FileHandle.nullDevice  // discard the SLA text (can be large)
    process.standardError = errorPipe

    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    // Accept the agreement; the extra lines are harmless if there's no SLA.
    input.fileHandleForWriting.write(Data(String(repeating: "y\n", count: 1000).utf8))
    try? input.fileHandleForWriting.close()

    if finished.wait(timeout: .now() + 300) == .timedOut {
      process.terminate()
      throw InstallError.toolFailed("hdiutil", "timed out attaching disk image")
    }
    if process.terminationStatus != 0 {
      let message =
        String(
          data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
      throw InstallError.toolFailed("hdiutil", message)
    }
  }

  /// True if the file's first bytes look like an HTML/XML document (a download
  /// that resolved to a web page rather than the real archive).
  private static func looksLikeHTML(_ file: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
    defer { try? handle.close() }
    let head = (try? handle.read(upToCount: 512)) ?? Data()
    guard let text = String(data: head, encoding: .utf8) else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html")
  }

  /// Find the first `.app` bundle in `directory` (shallow, then one level deep).
  private static func locateApp(in directory: URL) throws -> URL {
    let fm = FileManager.default
    let top = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    if let app = top.first(where: { $0.pathExtension == "app" }) { return app }
    for sub in top where (try? sub.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    {
      let nested = (try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil)) ?? []
      if let app = nested.first(where: { $0.pathExtension == "app" }) { return app }
    }
    throw InstallError.noAppInArchive
  }

  /// The archive's only top-level entry, when that entry is a tarball.
  private static func lonelyTarball(in directory: URL) throws -> URL? {
    let top = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    guard top.count == 1, let only = top.first,
      ArchiveFormat(inferringFrom: only) == .tar
    else { return nil }
    return only
  }

  private static func bundleID(of app: URL) -> String? {
    let plist = app.appendingPathComponent("Contents/Info.plist")
    return (NSDictionary(contentsOf: plist) as? [String: Any])?["CFBundleIdentifier"] as? String
  }

  /// Not `--strict`: it also rejects Finder metadata xattrs that vendors' archives
  /// carry onto otherwise intact, notarized bundles (Loop, Dropbox, Edge, pgAdmin).
  /// The seal and designated requirement are checked either way.
  static func signatureIsValid(_ app: URL) -> Bool {
    (try? run("/usr/bin/codesign", ["--verify", app.path])) != nil
  }

  /// The Developer ID team identifier from an app's code signature, or `nil` if
  /// unsigned / not set. `codesign -dvv` prints this to stderr (merged in `run`).
  static func teamIdentifier(_ app: URL) -> String? {
    guard let output = try? run("/usr/bin/codesign", ["-dvv", app.path]) else { return nil }
    for line in output.split(separator: "\n") where line.hasPrefix("TeamIdentifier=") {
      let value = line.dropFirst("TeamIdentifier=".count)
      return value == "not set" ? nil : String(value)
    }
    return nil
  }

  /// The team identifier of a `.pkg`'s leaf certificate ("1. Developer ID Installer:
  /// Name (TEAMID)"), or `nil` when the package is unsigned or its signature isn't
  /// trusted. `pkgutil` exits non-zero for those, which `run` turns into a throw.
  static func packageTeamIdentifier(_ pkg: URL) -> String? {
    guard let output = try? run("/usr/sbin/pkgutil", ["--check-signature", pkg.path]) else {
      return nil
    }
    guard
      let leaf = output.split(separator: "\n").lazy
        .map({ $0.trimmingCharacters(in: .whitespaces) })
        .first(where: { $0.hasPrefix("1. ") }),
      leaf.hasSuffix(")"), let open = leaf.lastIndex(of: "(")
    else { return nil }
    let team = leaf[leaf.index(after: open)..<leaf.index(before: leaf.endIndex)]
    guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) })
    else { return nil }
    return String(team)
  }

  private static func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(AppBranding.title)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  /// Run a tool and return its combined output. Always called off the main thread
  /// (the cooperative pool), so blocking here is fine. A `timeout` bounds hung tools
  /// — e.g. `hdiutil` waiting forever on a disk image's license agreement — so an
  /// install can't linger indefinitely. (Output is small for the tools we run, so
  /// reading after exit can't deadlock on a full pipe buffer.)
  @discardableResult
  private static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 600) throws
    -> String
  {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe

    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()

    if finished.wait(timeout: .now() + timeout) == .timedOut {
      process.terminate()
      throw InstallError.toolFailed(
        (tool as NSString).lastPathComponent, "timed out after \(Int(timeout))s")
    }

    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(data: output, encoding: .utf8) ?? ""
    if process.terminationStatus != 0 {
      throw InstallError.toolFailed((tool as NSString).lastPathComponent, text)
    }
    return text
  }
}

/// Bridges `URLSessionDownloadDelegate` callbacks to async/await with progress.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let onProgress: @Sendable (Double) -> Void
  var continuation: CheckedContinuation<URL, Error>?
  var session: URLSession?
  private var lastPercent = -1

  init(onProgress: @escaping @Sendable (Double) -> Void) {
    self.onProgress = onProgress
  }

  /// GitHub answers an authenticated asset request with a redirect to a pre-signed
  /// storage URL on another host, which rejects a request that also carries a token —
  /// and the token mustn't leak to a third-party host anyway.
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    var next = request
    if next.url?.host != task.originalRequest?.url?.host {
      next.setValue(nil, forHTTPHeaderField: "Authorization")
    }
    completionHandler(next)
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    guard totalBytesExpectedToWrite > 0 else { return }
    let percent = Int(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) * 100)
    guard percent != lastPercent else { return }  // throttle to whole percents
    lastPercent = percent
    onProgress(Double(percent) / 100)
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    // The HTTP error body still "downloads" successfully — check the status.
    if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
      continuation?.resume(throwing: InstallError.downloadFailed(http.statusCode))
      continuation = nil
      return
    }
    // `location` is removed once this returns, so move it out synchronously.
    do {
      var destination = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
      // Preserve the source extension. dmg/zip are content-sniffed, but `installer`
      // rejects a `.pkg` whose path has no recognizable package extension. Prefer the
      // final (post-redirect) URL — some download endpoints carry the real filename
      // only after redirecting (e.g. GOG's `…/download?path=…/foo.pkg` → `…/foo.pkg`).
      let extensions = [downloadTask.response?.url, downloadTask.originalRequest?.url]
      if let ext = extensions.compactMap({ $0?.pathExtension }).first(where: { !$0.isEmpty }) {
        destination.appendPathExtension(ext)
      }
      try FileManager.default.moveItem(at: location, to: destination)
      continuation?.resume(returning: destination)
    } catch {
      continuation?.resume(throwing: error)
    }
    continuation = nil
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error, continuation != nil {
      continuation?.resume(throwing: error)
      continuation = nil
    }
    session.finishTasksAndInvalidate()
  }
}
