import Cocoa
import ServiceManagement

// MARK: - 파일명 정규화

/// macOS가 전통적으로 분해하지 않는 범위. NFC로 합치면 다른 글자로 바뀔 수 있어
/// (예: 호환용 한자) 그대로 둔다.
private func isProtectedScalar(_ v: UInt32) -> Bool {
    (0x2000...0x2FFF).contains(v) || (0xF900...0xFAFF).contains(v) || (0x2F800...0x2FAFF).contains(v)
}

/// 자소 분리형(NFD) 이름을 조합형(NFC)으로 바꾼 이름을 돌려준다.
func composedName(_ name: String) -> String {
    var out = String.UnicodeScalarView()
    var segment = String.UnicodeScalarView()
    func flush() {
        guard !segment.isEmpty else { return }
        out.append(contentsOf: String(segment).precomposedStringWithCanonicalMapping.unicodeScalars)
        segment.removeAll()
    }
    for scalar in name.unicodeScalars {
        if isProtectedScalar(scalar.value) {
            flush()
            out.append(scalar)
        } else {
            segment.append(scalar)
        }
    }
    flush()
    return String(out)
}

/// Swift의 == 는 NFD와 NFC를 같은 문자열로 보므로 바이트 단위로 비교한다.
func sameBytes(_ a: String, _ b: String) -> Bool {
    a.utf8.elementsEqual(b.utf8)
}

func parentDirectory(of path: String) -> String {
    guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
    return String(path[..<slash])
}

// MARK: - 변환기

struct RenameRecord {
    let path: String
    let date: Date
}

final class Fixer {
    var roots: [String]
    var userExcludes: [String]
    var onRename: ((RenameRecord) -> Void)?

    private let libraryPath = NSHomeDirectory() + "/Library"
    private let skippedDirNames: Set<String> = ["node_modules"]
    /// 패키지 내부는 이름을 바꾸면 앱이나 보관함이 깨질 수 있어 들어가지 않는다.
    private let packageExtensions: Set<String> = [
        "app", "framework", "bundle", "plugin", "kext", "appex", "xpc", "pkg", "mpkg",
        "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle",
        "logicx", "band", "xcodeproj", "xcworkspace", "xcassets", "playground",
        "sparsebundle", "download", "rtfd", "key", "pages", "numbers",
    ]
    /// 내려받는 중인 임시 파일은 건드리지 않는다.
    private let temporaryExtensions: Set<String> = ["download", "crdownload", "part", "partial", "tmp"]
    private var recentRenames: [String: [Date]] = [:]

    init(roots: [String], userExcludes: [String]) {
        self.roots = roots
        self.userExcludes = userExcludes
    }

    private func isUnder(_ path: String, _ base: String) -> Bool {
        sameBytes(path, base) || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// 이 폴더 안의 항목을 검사해도 되는지.
    func shouldScan(_ rawDir: String) -> Bool {
        let dir = rawDir.precomposedStringWithCanonicalMapping
        guard let root = roots.first(where: { isUnder(dir, $0.precomposedStringWithCanonicalMapping) }) else {
            return false
        }
        if isUnder(dir, libraryPath) { return false }
        for exclude in userExcludes where isUnder(dir, exclude.precomposedStringWithCanonicalMapping) {
            return false
        }
        let relative = dir.dropFirst(root.precomposedStringWithCanonicalMapping.count)
        for component in relative.split(separator: "/") {
            if component.hasPrefix(".") { return false }
            if skippedDirNames.contains(String(component)) { return false }
            let ext = (String(component) as NSString).pathExtension.lowercased()
            if packageExtensions.contains(ext) { return false }
        }
        return true
    }

    /// 폴더 하나를 검사한다. 이름을 바꾼 폴더와 recursive 지정 시에는 하위까지 들어간다.
    @discardableResult
    func scan(_ dir: String, recursive: Bool) -> Int {
        guard shouldScan(dir), let handle = opendir(dir) else { return 0 }
        var entries: [(name: String, type: UInt8)] = []
        while let entry = readdir(handle) {
            let name: String? = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(validatingUTF8: $0)
                }
            }
            if let name = name { entries.append((name, entry.pointee.d_type)) }
        }
        closedir(handle)

        var count = 0
        for entry in entries {
            if entry.name.hasPrefix(".") { continue }
            var currentName = entry.name
            var renamed = false
            let ext = (entry.name as NSString).pathExtension.lowercased()
            if !temporaryExtensions.contains(ext) {
                let composed = composedName(entry.name)
                if !sameBytes(entry.name, composed), rename(in: dir, from: entry.name, to: composed) {
                    currentName = composed
                    renamed = true
                    count += 1
                }
            }
            guard recursive || renamed else { continue }
            let childPath = dir + "/" + currentName
            var isDirectory = entry.type == UInt8(DT_DIR)
            if entry.type == UInt8(DT_UNKNOWN) {
                var info = stat()
                isDirectory = lstat(childPath, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            }
            if isDirectory { count += scan(childPath, recursive: true) }
        }
        return count
    }

    private func rename(in dir: String, from oldName: String, to newName: String) -> Bool {
        let source = dir + "/" + oldName
        let target = dir + "/" + newName
        var sourceInfo = stat()
        var targetInfo = stat()
        guard lstat(source, &sourceInfo) == 0 else { return false }
        // 조합형 이름의 "다른" 파일이 이미 있으면 덮어쓰지 않는다.
        if lstat(target, &targetInfo) == 0,
           !(sourceInfo.st_ino == targetInfo.st_ino && sourceInfo.st_dev == targetInfo.st_dev) {
            return false
        }
        // 다른 프로그램이 계속 분리형으로 되돌리는 경우 무한 반복을 막는다.
        let now = Date()
        let history = (recentRenames[target] ?? []).filter { now.timeIntervalSince($0) < 60 }
        if history.count >= 3 {
            recentRenames[target] = history
            return false
        }
        guard Darwin.rename(source, target) == 0 else { return false }
        recentRenames[target] = history + [now]
        if recentRenames.count > 2000 { recentRenames.removeAll() }
        onRename?(RenameRecord(path: target, date: now))
        return true
    }
}

// MARK: - 폴더 감시

final class Watcher {
    let fixer: Fixer
    let queue: DispatchQueue
    private var stream: FSEventStreamRef?

    init(fixer: Fixer, queue: DispatchQueue) {
        self.fixer = fixer
        self.queue = queue
    }

    var isRunning: Bool { stream != nil }

    func start() {
        stop()
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, watcherCallback, &context, fixer.roots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.7, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        stream = created
    }

    func stop() {
        guard let current = stream else { return }
        FSEventStreamStop(current)
        FSEventStreamInvalidate(current)
        FSEventStreamRelease(current)
        stream = nil
    }

    fileprivate func handle(paths: [String], flags: [UInt32]) {
        var directories: [String] = []
        var recursiveDirectories: [String] = []
        var seen = Set<[UInt8]>()
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let isDir = UInt32(kFSEventStreamEventFlagItemIsDir)
        let arrived = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed)

        for (path, flag) in zip(paths, flags) {
            if flag & mustScan != 0 {
                recursiveDirectories.append(path)
                continue
            }
            let parent = parentDirectory(of: path)
            if seen.insert(Array(parent.utf8)).inserted { directories.append(parent) }
            // 통째로 옮겨 온 폴더는 하위 항목 이벤트가 따로 오지 않는다.
            if flag & isDir != 0, flag & arrived != 0 { recursiveDirectories.append(path) }
        }
        for directory in directories { fixer.scan(directory, recursive: false) }
        for directory in recursiveDirectories { fixer.scan(directory, recursive: true) }
    }
}

private let watcherCallback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
    guard let info = info else { return }
    let watcher = Unmanaged<Watcher>.fromOpaque(info).takeUnretainedValue()
    let paths = (Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as NSArray) as? [String] ?? []
    let flags = Array(UnsafeBufferPointer(start: eventFlags, count: count))
    watcher.handle(paths: paths, flags: flags)
}

// MARK: - 제외 폴더 설정 창

final class SettingsController: NSObject, NSTableViewDataSource, NSWindowDelegate {
    var items: [String]
    var onChange: (([String]) -> Void)?
    private var window: NSWindow?
    private let table = NSTableView()

    init(items: [String]) {
        self.items = items
    }

    func show() {
        if window == nil { buildWindow() }
        table.reloadData()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    private func buildWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 380),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "제외 폴더"
        window.isReleasedWhenClosed = false
        guard let content = window.contentView else { return }

        let note = NSTextField(wrappingLabelWithString:
            "아래 폴더와 그 하위는 검사하지 않습니다.\n"
            + "라이브러리 폴더, 숨김 폴더, 앱·보관함 패키지 내부, node_modules는 항상 제외됩니다.")
        note.frame = NSRect(x: 20, y: 320, width: 500, height: 44)
        note.textColor = .secondaryLabelColor
        content.addSubview(note)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        column.width = 480
        column.isEditable = false
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.allowsMultipleSelection = true

        let scroll = NSScrollView(frame: NSRect(x: 20, y: 60, width: 500, height: 250))
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        content.addSubview(scroll)

        let add = NSButton(title: "폴더 추가…", target: self, action: #selector(addFolder))
        add.frame = NSRect(x: 20, y: 16, width: 110, height: 32)
        content.addSubview(add)

        let remove = NSButton(title: "선택 삭제", target: self, action: #selector(removeSelected))
        remove.frame = NSRect(x: 136, y: 16, width: 100, height: 32)
        content.addSubview(remove)

        self.window = window
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        (items[row] as NSString).abbreviatingWithTildeInPath
    }

    @objc private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "제외"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !items.contains(url.path) { items.append(url.path) }
        table.reloadData()
        onChange?(items)
    }

    @objc private func removeSelected() {
        for index in table.selectedRowIndexes.reversed() { items.remove(at: index) }
        table.reloadData()
        onChange?(items)
    }
}

// MARK: - 메뉴 막대

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let queue = DispatchQueue(label: "local.jasoguard.fixer")
    private var statusItem: NSStatusItem!
    private var fixer: Fixer!
    private var watcher: Watcher!
    private var settings: SettingsController!
    private var recent: [RenameRecord] = []
    private var total = 0
    private var scanning = false
    private var lastScanResult: String?
    private var testRoots: [String]?
    private let logURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/JasoGuard.log")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 개발용: --root <폴더> 로 감시 대상을 바꿔 시험할 수 있다.
        let arguments = CommandLine.arguments
        var roots: [String] = []
        for (index, argument) in arguments.enumerated() where argument == "--root" && index + 1 < arguments.count {
            roots.append(arguments[index + 1])
        }
        testRoots = roots.isEmpty ? nil : roots

        total = defaults.integer(forKey: "total")
        let excludes = defaults.stringArray(forKey: "excludes") ?? []
        fixer = Fixer(roots: currentRoots(), userExcludes: excludes)
        fixer.onRename = { [weak self] record in
            DispatchQueue.main.async { self?.didRename(record) }
        }
        watcher = Watcher(fixer: fixer, queue: queue)
        settings = SettingsController(items: excludes)
        settings.onChange = { [weak self] items in
            guard let self = self else { return }
            self.defaults.set(items, forKey: "excludes")
            self.queue.async { self.fixer.userExcludes = items }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "한"
        statusItem.button?.toolTip = "자소 지킴이"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        if !defaults.bool(forKey: "paused") { watcher.start() }
        refreshIcon()
    }

    private func currentRoots() -> [String] {
        if let testRoots = testRoots { return testRoots }
        var roots = [NSHomeDirectory()]
        if defaults.bool(forKey: "watchVolumes") { roots.append("/Volumes") }
        return roots
    }

    private func refreshIcon() {
        statusItem.button?.appearsDisabled = !watcher.isRunning
    }

    private func didRename(_ record: RenameRecord) {
        total += 1
        defaults.set(total, forKey: "total")
        recent.insert(record, at: 0)
        if recent.count > 15 { recent.removeLast() }
        let stamp = ISO8601DateFormatter().string(from: record.date)
        guard let line = "\(stamp)\t\(record.path)\n".data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: logURL)
        }
    }

    // MARK: 메뉴 구성

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let state = scanning ? "전체 검사 중…" : (watcher.isRunning ? "감시 중" : "일시정지됨")
        menu.addItem(disabled("\(state) · 지금까지 \(total)개 변환"))
        if let lastScanResult = lastScanResult { menu.addItem(disabled(lastScanResult)) }
        menu.addItem(item(watcher.isRunning ? "일시정지" : "다시 시작", #selector(togglePause)))
        menu.addItem(.separator())

        let recentItem = NSMenuItem(title: "최근 변환", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        if recent.isEmpty {
            recentMenu.addItem(disabled("아직 없음"))
        } else {
            for record in recent {
                let entry = item((record.path as NSString).lastPathComponent, #selector(reveal(_:)))
                entry.representedObject = record.path
                entry.toolTip = (record.path as NSString).abbreviatingWithTildeInPath
                recentMenu.addItem(entry)
            }
        }
        recentItem.submenu = recentMenu
        menu.addItem(recentItem)

        let scanItem = item("지금 전체 검사…", #selector(fullScan))
        scanItem.isEnabled = !scanning
        menu.addItem(scanItem)
        menu.addItem(.separator())

        menu.addItem(item("제외 폴더…", #selector(openSettings)))
        let volumes = item("외장 디스크도 감시", #selector(toggleVolumes))
        volumes.state = defaults.bool(forKey: "watchVolumes") ? .on : .off
        menu.addItem(volumes)
        let login = item("로그인 시 자동 실행", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item("전체 디스크 접근 권한 설정 열기…", #selector(openFullDiskAccess)))
        menu.addItem(.separator())
        menu.addItem(item("자소 지킴이 종료", #selector(quit)))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        return menuItem
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menuItem.isEnabled = false
        return menuItem
    }

    // MARK: 동작

    @objc private func togglePause() {
        if watcher.isRunning { watcher.stop() } else { watcher.start() }
        defaults.set(!watcher.isRunning, forKey: "paused")
        refreshIcon()
    }

    @objc private func reveal(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func fullScan() {
        let alert = NSAlert()
        alert.messageText = "지금 전체 검사를 할까요?"
        alert.informativeText = "감시 대상 폴더 전체에서 자소가 분리된 파일·폴더 이름을 찾아 모두 조합형으로 바꿉니다. "
            + "제외 폴더는 건너뜁니다. 파일이 많으면 시간이 걸릴 수 있습니다."
        alert.addButton(withTitle: "검사 시작")
        alert.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        scanning = true
        lastScanResult = nil
        queue.async {
            var count = 0
            for root in self.fixer.roots { count += self.fixer.scan(root, recursive: true) }
            DispatchQueue.main.async {
                self.scanning = false
                self.lastScanResult = "전체 검사 완료: \(count)개 변환"
            }
        }
    }

    @objc private func openSettings() {
        settings.show()
    }

    @objc private func toggleVolumes() {
        defaults.set(!defaults.bool(forKey: "watchVolumes"), forKey: "watchVolumes")
        let roots = currentRoots()
        let wasRunning = watcher.isRunning
        watcher.stop()
        queue.async {
            self.fixer.roots = roots
            DispatchQueue.main.async {
                if wasRunning { self.watcher.start() }
                self.refreshIcon()
            }
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "로그인 항목을 변경하지 못했습니다"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func openFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()
