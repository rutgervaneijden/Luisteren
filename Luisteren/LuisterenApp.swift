//
//  LuisterenApp.swift
//  Luisteren
//
//  Created by rutger on 11/26/26.
//

import SwiftUI
import AVFoundation
import Combine
import Network
import UniformTypeIdentifiers
import MediaPlayer

@main
struct LuisterenApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

struct Station: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var urlString: String
    var logoURLString: String = ""

    var url: URL? { URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) }
    var logoURL: URL? {
        let s = logoURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : URL(string: s)
    }
}

extension Station {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        urlString = try c.decode(String.self, forKey: .urlString)
        logoURLString = try c.decodeIfPresent(String.self, forKey: .logoURLString) ?? ""
    }
}

final class StationStore: ObservableObject {
    static let defaultStations: [Station] = [
        Station(name: "NPO Radio 1",
                urlString: "https://icecast.omroep.nl/radio1-bb-aac",
                logoURLString: "https://www.nporadio1.nl/svg/npo_radio1_logo.svg")
    ]

    private let stationsKey = "stations"
    private let selectedKey = "selectedStationID"

    @Published var stations: [Station] { didSet { save() } }
    @Published var selectedID: UUID? {
        didSet { UserDefaults.standard.set(selectedID?.uuidString, forKey: selectedKey) }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: stationsKey),
           let decoded = try? JSONDecoder().decode([Station].self, from: data) {
            stations = decoded
        } else {
            stations = StationStore.defaultStations
        }
        if let s = UserDefaults.standard.string(forKey: selectedKey) { selectedID = UUID(uuidString: s) }
        if selectedStation == nil { selectedID = stations.first?.id }
    }

    var selectedStation: Station? { stations.first { $0.id == selectedID } }

    func resetToDefaults() {
        stations = StationStore.defaultStations
        selectedID = stations.first?.id
    }

    private func save() {
        if let data = try? JSONEncoder().encode(stations) {
            UserDefaults.standard.set(data, forKey: stationsKey)
        }
    }
}

final class RadioPlayer: NSObject, ObservableObject, AVPlayerItemMetadataOutputPushDelegate {
    @Published private(set) var isPlaying = false
    @Published private(set) var nowPlaying: String?

    private var player: AVPlayer?
    private var metadataOutput: AVPlayerItemMetadataOutput?

    private var currentStation: Station?
    private var itemObservers: [NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?
    private var watchdog: Timer?
    private var lastTime: Double = -1
    private var lastProgress = Date()
    private var retryWork: DispatchWorkItem?
    private var retryCount = 0
    private var sleeping = false

    private let pathMonitor = NWPathMonitor()
    private var networkAvailable = true

    private let stallTimeout: TimeInterval = 12

    override init() {
        super.init()

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(willSleep),
                       name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(didWake),
                       name: NSWorkspace.didWakeNotification, object: nil)

        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let available = path.status == .satisfied
            let regained = available && !self.networkAvailable
            self.networkAvailable = available
            if regained, self.currentStation != nil, !self.sleeping {
                self.retryCount = 0
                self.scheduleReconnect(after: 1)
            }
        }
        pathMonitor.start(queue: .main)
    }

    deinit {
        pathMonitor.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        tearDownStream()
    }

    func play(_ station: Station) {
        stop()
        guard station.url != nil else { return }
        currentStation = station
        isPlaying = true
        retryCount = 0
        startStream()
    }

    func stop() {
        currentStation = nil
        tearDownStream()
        isPlaying = false
        nowPlaying = nil
    }

    private func startStream() {
        tearDownStream()
        guard let station = currentStation, let url = station.url else { return }

        let item = AVPlayerItem(url: url)
        let output = AVPlayerItemMetadataOutput(identifiers: nil)
        output.setDelegate(self, queue: .main)
        item.add(output)
        metadataOutput = output

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                DispatchQueue.main.async { self?.streamFailed() }
            }
        }
        let nc = NotificationCenter.default
        for name in [AVPlayerItem.failedToPlayToEndTimeNotification,
                     AVPlayerItem.didPlayToEndTimeNotification] { // a live stream "ending" = server dropped us
            itemObservers.append(nc.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                self?.streamFailed()
            })
        }

        let p = AVPlayer(playerItem: item)
        player = p
        p.play()

        lastTime = -1
        lastProgress = Date()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkProgress() }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func tearDownStream() {
        watchdog?.invalidate(); watchdog = nil
        retryWork?.cancel(); retryWork = nil
        statusObservation?.invalidate(); statusObservation = nil
        itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
        itemObservers.removeAll()

        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        metadataOutput = nil
    }

    private func checkProgress() {
        guard let player, currentStation != nil, !sleeping else { return }

        let t = player.currentTime().seconds
        if t.isFinite, abs(t - lastTime) > 0.01 {
            lastTime = t
            lastProgress = Date()
            if player.timeControlStatus == .playing { retryCount = 0 }
            return
        }
        if Date().timeIntervalSince(lastProgress) > stallTimeout {
            streamFailed()
        }
    }

    private func streamFailed() {
        guard currentStation != nil, !sleeping else { return }
        scheduleReconnect(after: nil)
    }

    private func scheduleReconnect(after delay: TimeInterval?) {
        guard currentStation != nil else { return }
        retryWork?.cancel()
        watchdog?.invalidate(); watchdog = nil

        let wait = delay ?? min(pow(2, Double(retryCount)), 15)
        retryCount += 1

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.currentStation != nil, !self.sleeping else { return }
            self.startStream()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    @objc private func willSleep() {
        guard currentStation != nil else { return }
        sleeping = true
        tearDownStream()
    }

    @objc private func didWake() {
        guard sleeping else { return }
        sleeping = false
        guard currentStation != nil else { return }
        retryCount = 0
        scheduleReconnect(after: 2)
    }

    func metadataOutput(_ output: AVPlayerItemMetadataOutput,
                        didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
                        from track: AVPlayerItemTrack?) {
        guard output === metadataOutput else { return }

        let items = groups.flatMap { $0.items }
        let titleItem = items.first { $0.identifier == .icyMetadataStreamTitle }
            ?? items.first { $0.commonKey == .commonKeyTitle }
        guard let titleItem else { return }

        Task { @MainActor [weak self] in
            let value = try? await titleItem.load(.stringValue)
            guard let self, output === self.metadataOutput else { return }
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.nowPlaying = trimmed.isEmpty ? nil : trimmed
        }
    }
}

enum LogoStorage {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Luisteren/Logos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func importImage(from src: URL, stationID: UUID) -> String? {
        let ext = src.pathExtension.lowercased()
        let name = "\(stationID.uuidString)-\(UUID().uuidString.prefix(8))" + (ext.isEmpty ? "" : ".\(ext)")
        let dest = directory.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            return dest.absoluteString
        } catch {
            NSSound.beep()
            return nil
        }
    }

    static func removeIfLocal(_ urlString: String) {
        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: s), url.isFileURL,
              url.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

final class LogoCache {
    static let shared = LogoCache()
    private let cache = NSCache<NSString, NSImage>()
    private let trayCache = NSCache<NSString, NSImage>()
    private let artworkCache = NSCache<NSString, NSImage>()
    private var inFlight = Set<String>()

    let didLoad = PassthroughSubject<Void, Never>()

    private func key(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    func image(for urlString: String) -> NSImage? {
        cache.object(forKey: key(urlString) as NSString)
    }

    func trayImage(for urlString: String) -> NSImage? {
        trayCache.object(forKey: key(urlString) as NSString)
    }

    func artwork(for urlString: String) -> NSImage? {
        artworkCache.object(forKey: key(urlString) as NSString)
    }

    func load(_ urlString: String) {
        let k = key(urlString)
        guard !k.isEmpty, let url = URL(string: k),
              cache.object(forKey: k as NSString) == nil,
              !inFlight.contains(k) else { return }
        inFlight.insert(k)

        let finish: (Data?) -> Void = { [weak self] data in
            let source = data.flatMap { NSImage(data: $0) }
            let icon = source.map { Self.menuIcon(from: $0) }
            let tray = source.map { Self.trayIcon(from: $0) }
            let art = source.map { Self.squareArtwork(from: $0) }
            DispatchQueue.main.async {
                self?.inFlight.remove(k)
                if let icon {
                    if let art { self?.artworkCache.setObject(art, forKey: k as NSString) }
                    self?.cache.setObject(icon, forKey: k as NSString)
                    if let tray { self?.trayCache.setObject(tray, forKey: k as NSString) }
                    self?.didLoad.send()
                }
            }
        }

        if url.isFileURL {
            DispatchQueue.global(qos: .userInitiated).async { finish(try? Data(contentsOf: url)) }
        } else {
            URLSession.shared.dataTask(with: url) { data, _, _ in finish(data) }.resume()
        }
    }

    private static func trayIcon(from src: NSImage) -> NSImage {
        let maxWidth: CGFloat = 36
        let maxHeight: CGFloat = 18
        let s = src.size
        guard s.width > 0, s.height > 0 else { return src }

        let scale = min(maxWidth / s.width, maxHeight / s.height)
        let size = NSSize(width: s.width * scale, height: s.height * scale)
        return NSImage(size: size, flipped: false) { rect in
            src.draw(in: rect)
            return true
        }
    }

    private static func squareArtwork(from src: NSImage) -> NSImage {
        let side: CGFloat = 600
        let light = isLightLogo(src)
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            if light {
                NSColor(white: 0.12, alpha: 1).setFill()
                rect.fill()
            }
            let s = src.size
            guard s.width > 0, s.height > 0 else { return false }
            let inner = rect.insetBy(dx: side * 0.08, dy: side * 0.08)
            let scale = min(inner.width / s.width, inner.height / s.height)
            let w = s.width * scale, h = s.height * scale
            src.draw(in: NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
            return true
        }
    }

    private static func isLightLogo(_ src: NSImage) -> Bool {
        let n = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return false }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let rect = NSRect(x: 0, y: 0, width: n, height: n)
        NSColor.clear.set()
        rect.fill(using: .copy)
        let s = src.size
        if s.width > 0, s.height > 0 {
            let scale = min(rect.width / s.width, rect.height / s.height)
            let w = s.width * scale, h = s.height * scale
            src.draw(in: NSRect(x: (rect.width - w) / 2, y: (rect.height - h) / 2, width: w, height: h))
        }
        NSGraphicsContext.restoreGraphicsState()

        var weight = 0.0, luminance = 0.0, transparent = 0
        for y in 0..<n {
            for x in 0..<n {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let a = Double(c.alphaComponent)
                if a < 0.1 { transparent += 1; continue }
                let lum = 0.299 * Double(c.redComponent) + 0.587 * Double(c.greenComponent) + 0.114 * Double(c.blueComponent)
                luminance += a * lum
                weight += a
            }
        }
        guard weight > 0 else { return false }
        let hasTransparency = Double(transparent) / Double(n * n) > 0.02
        return hasTransparency && luminance / weight > 0.75
    }

    private static func menuIcon(from src: NSImage) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        return NSImage(size: size, flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
            let s = src.size
            guard s.width > 0, s.height > 0 else { return false }
            let scale = min(rect.width / s.width, rect.height / s.height)
            let w = s.width * scale, h = s.height * scale
            src.draw(in: NSRect(x: (rect.width - w) / 2, y: (rect.height - h) / 2, width: w, height: h))
            return true
        }
    }
}

struct EditStationsView: View {
    @ObservedObject var store: StationStore
    @State private var confirmReset = false

    var body: some View {
        VStack(spacing: 0) {
            List {
                ForEach($store.stations) { $station in
                    HStack(spacing: 8) {
                        TextField("Name", text: $station.name).frame(width: 150)
                        TextField("Stream URL", text: $station.urlString)
                        TextField("Logo URL or upload →", text: $station.logoURLString).frame(width: 170)
                        Button { chooseLogo(for: $station) } label: { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.borderless)
                            .help("Upload logo image…")
                        LogoThumb(urlString: station.logoURLString)
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 4))

                        Button { delete(station) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help("Delete station")
                    }
                }
                .onMove { store.stations.move(fromOffsets: $0, toOffset: $1) }
            }

            Divider()

            HStack {
                Button {
                    store.stations.append(Station(name: "New Station", urlString: "https://"))
                    if store.selectedID == nil { store.selectedID = store.stations.last?.id }
                } label: { Label("Add Station", systemImage: "plus") }

                Button(role: .destructive) {
                    confirmReset = true
                } label: { Label("Reset to Defaults", systemImage: "arrow.counterclockwise") }

                Spacer()
                Text("Drag rows to reorder").font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
            .alert("Reset to default stations?", isPresented: $confirmReset) {
                Button("Reset", role: .destructive) { store.resetToDefaults() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This replaces your current station list with the defaults. This can't be undone.")
            }
        }
        .frame(minWidth: 740, minHeight: 280)
    }

    private func chooseLogo(for station: Binding<Station>) {
        let panel = NSOpenPanel()
        panel.title = "Choose Station Logo"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let src = panel.url else { return }

        let old = station.wrappedValue.logoURLString
        if let new = LogoStorage.importImage(from: src, stationID: station.wrappedValue.id) {
            station.wrappedValue.logoURLString = new
            LogoStorage.removeIfLocal(old)
        }
    }

    private func delete(_ station: Station) {
        LogoStorage.removeIfLocal(station.logoURLString)
        store.stations.removeAll { $0.id == station.id }
        if store.selectedID == station.id { store.selectedID = store.stations.first?.id }
    }
}

struct LogoThumb: View {
    let urlString: String

    var body: some View {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: trimmed)
        if let url, url.isFileURL, let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable().scaledToFit()
        } else {
            AsyncImage(url: trimmed.isEmpty ? nil : url) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = StationStore()
    private let player = RadioPlayer()
    private var statusItem: NSStatusItem!
    private var editWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installEditShortcuts()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateTrayIcon()

        Publishers.Merge3(
            store.$selectedID.map { _ in () },
            store.$stations.map { _ in () },
            LogoCache.shared.didLoad
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.updateTrayIcon() }
        .store(in: &cancellables)

        player.$isPlaying
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in self?.statusItem.button?.alphaValue = playing ? 1.0 : 0.5 }
            .store(in: &cancellables)

        Publishers.CombineLatest3(store.$selectedID, player.$isPlaying, player.$nowPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id, playing, nowPlaying in
                guard let self else { return }
                let name = self.store.stations.first { $0.id == id }?.name ?? "Radio"
                if playing, let nowPlaying {
                    self.statusItem?.button?.toolTip = "\(name)\n\(nowPlaying)"
                } else {
                    self.statusItem?.button?.toolTip = name
                }
            }
            .store(in: &cancellables)

        store.$stations
            .debounce(for: .seconds(0.5), scheduler: DispatchQueue.main)
            .sink { stations in stations.forEach { LogoCache.shared.load($0.logoURLString) } }
            .store(in: &cancellables)

        setupRemoteCommands()

        Publishers.CombineLatest4(store.$selectedID, store.$stations, player.$isPlaying, player.$nowPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id, stations, playing, track in
                self?.updateNowPlaying(station: stations.first { $0.id == id }, playing: playing, track: track)
            }
            .store(in: &cancellables)

        LogoCache.shared.didLoad
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                self.updateNowPlaying(station: self.store.selectedStation,
                                      playing: self.player.isPlaying,
                                      track: self.player.nowPlaying)
            }
            .store(in: &cancellables)
    }

    private func startPlayback() {
        if let station = store.selectedStation {
            player.play(station)
        } else {
            openEditor()
        }
    }

    private func stopPlayback() {
        player.stop()
    }

    private func togglePlayback() {
        player.isPlaying ? stopPlayback() : startPlayback()
    }

    private func changeStation(by offset: Int) {
        let stations = store.stations
        guard !stations.isEmpty else { return }
        let current = stations.firstIndex { $0.id == store.selectedID } ?? 0
        let n = stations.count
        let next = stations[((current + offset) % n + n) % n]
        store.selectedID = next.id
        player.play(next)
    }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()

        func bind(_ command: MPRemoteCommand, _ action: @escaping (AppDelegate) -> Void) {
            command.isEnabled = true
            command.addTarget { [weak self] _ in
                DispatchQueue.main.async { if let self { action(self) } }
                return .success
            }
        }

        bind(c.playCommand)            { $0.startPlayback() }
        bind(c.pauseCommand)           { $0.stopPlayback() }
        bind(c.stopCommand)            { $0.stopPlayback() }
        bind(c.togglePlayPauseCommand) { $0.togglePlayback() }
        bind(c.nextTrackCommand)       { $0.changeStation(by: 1) }
        bind(c.previousTrackCommand)   { $0.changeStation(by: -1) }
    }

    private func updateNowPlaying(station: Station?, playing: Bool, track: String?) {
        let center = MPNowPlayingInfoCenter.default()
        guard let station else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }

        var info: [String: Any] = [
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPMediaItemPropertyAlbumTitle: station.name
        ]

        if playing, let track {
            if let range = track.range(of: " - ") {
                info[MPMediaItemPropertyArtist] = String(track[..<range.lowerBound])
                info[MPMediaItemPropertyTitle] = String(track[range.upperBound...])
            } else {
                info[MPMediaItemPropertyTitle] = track
                info[MPMediaItemPropertyArtist] = station.name
            }
        } else {
            info[MPMediaItemPropertyTitle] = station.name
        }

        if let image = LogoCache.shared.artwork(for: station.logoURLString) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }

        center.nowPlayingInfo = info
        center.playbackState = playing ? .playing : .paused
    }

    private func installEditShortcuts() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command || flags == [.command, .shift],
                  let key = event.charactersIgnoringModifiers?.lowercased() else { return event }

            let action: Selector?
            switch key {
            case "x": action = #selector(NSText.cut(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "v": action = #selector(NSText.paste(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))
            default:  action = nil
            }

            if let action, NSApp.sendAction(action, to: nil, from: nil) { return nil } // handled
            return event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func updateTrayIcon() {
        guard let button = statusItem?.button else { return }

        if let station = store.selectedStation,
           !station.logoURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let logo = LogoCache.shared.trayImage(for: station.logoURLString) {
                logo.isTemplate = false
                button.image = logo
                return
            }
            LogoCache.shared.load(station.logoURLString)
        }

        let ear = NSImage(systemSymbolName: "ear", accessibilityDescription: "Radio")
        ear?.isTemplate = true
        button.image = ear
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu()
        } else {
            togglePlayback()
        }
    }

    private func showMenu() {
        let menu = NSMenu()

        if player.isPlaying, let station = store.selectedStation {
            let header = NSMenuItem(title: station.name, action: nil, keyEquivalent: "")
            header.image = LogoCache.shared.image(for: station.logoURLString)
            header.isEnabled = false
            menu.addItem(header)

            let track = NSMenuItem(title: player.nowPlaying ?? "No track info", action: nil, keyEquivalent: "")
            track.isEnabled = false
            menu.addItem(track)

            menu.addItem(.separator())
        }

        if store.stations.isEmpty {
            let empty = NSMenuItem(title: "No stations", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for station in store.stations {
            let item = NSMenuItem(title: station.name, action: #selector(stationChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = station.id
            item.state = station.id == store.selectedID ? .on : .off
            item.image = LogoCache.shared.image(for: station.logoURLString)
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let edit = NSMenuItem(title: "Edit Stations…", action: #selector(openEditor), keyEquivalent: "")
        edit.target = self
        menu.addItem(edit)
        let about = NSMenuItem(title: "About Luisteren…", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Luisteren", action: #selector(quitApp), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func stationChosen(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let station = store.stations.first(where: { $0.id == id }) else { return }
        store.selectedID = id
        player.play(station)
    }

    @objc private func showAbout() {
        DispatchQueue.main.async {
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }

            let credits = NSMutableAttributedString(
                string: "By: Rutger van Eijden (rvaneijden@mac.com)\n\n"
                      + "A tiny menu bar radio player.\n\n"
                      + "Click the icon to play or stop. Right-click for stations and settings. "
                      + "Media keys and Now Playing are supported, and streams reconnect automatically "
                      + "after network drops or sleep.",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.labelColor
                ])
            let centered = NSMutableParagraphStyle()
            centered.alignment = .center
            credits.addAttribute(.paragraphStyle, value: centered,
                                 range: NSRange(location: 0, length: credits.length))

            NSApp.orderFrontStandardAboutPanel(options: [
                .applicationName: "Luisteren",
                .credits: credits
            ])
        }
    }

    @objc private func quitApp() {
        player.stop()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        NSApp.terminate(nil)
    }

    @objc private func openEditor() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            if self.editWindow == nil {
                let window = NSWindow(contentViewController: NSHostingController(rootView: EditStationsView(store: self.store)))
                window.title = "Edit Stations"
                window.styleMask = [.titled, .closable, .resizable]
                window.setContentSize(NSSize(width: 800, height: 360))
                window.isReleasedWhenClosed = false
                window.center()
                self.editWindow = window
            }

            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
            self.editWindow?.makeKeyAndOrderFront(nil)
            self.editWindow?.orderFrontRegardless()
        }
    }
}
