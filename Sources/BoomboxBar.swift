// BoomboxBar — menu bar controller for JBL speakers that speak the legacy "AA" BLE protocol
// (verified on JBL Boombox 3, PID 206D). Control channel: ExcelPoint GATT service.
//
// Frame: AA <cmd> <len> <payload>   (cmds 92 96 97 98 99 use a 2-byte BE length)
//   AA 11 00                -> AA 12 .. per token: 00 <token> <value>   (device info)
//   AA 41 00                -> AA 42 04 <fw bytes>
//   AA 6C 01 00             -> AA 6D .. <count> <active> { <id> <n> (<band> <int8>)*n }*
//   AA 6E 08 <id> 03 01 b 02 m 03 t  -> AA 00 02 6E 00   (id C1 = custom; id 01 selects Signature)

import SwiftUI
import CoreBluetooth
import IOBluetooth
import CoreAudio
import AudioToolbox
import ServiceManagement
import UserNotifications
import Carbon.HIToolbox

let SVC    = CBUUID(string: "65786365-6C70-6F69-6E74-2E636F6D0000")
let NOTIFY = CBUUID(string: "65786365-6C70-6F69-6E74-2E636F6D0001")
let WRITE  = CBUUID(string: "65786365-6C70-6F69-6E74-2E636F6D0002")
let HARMAN_COMPANY_ID: [UInt8] = [0x57, 0x00]

let PRESET_SIGNATURE: UInt8 = 0x01
let PRESET_CUSTOM: UInt8 = 0xC1

final class Speaker: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    // Published state
    @Published var status = "Searching…"
    @Published var linked = false
    @Published var name = "JBL"
    @Published var battery: Int?
    @Published var charging = false
    @Published var firmware = ""
    @Published var productID = ""
    @Published var activePreset: UInt8 = PRESET_SIGNATURE
    @Published var custom: [Double] = [0, 0, 0]
    @Published var audioConnected = false
    @Published var audioBusy = false
    @Published var isOutput = false
    @Published var hasVolume = false
    @Published var volume: Double = 0.5

    private var cm: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var buf = [UInt8]()
    private var poll: Timer?
    private var connectTimeout: DispatchWorkItem?
    private let defaults = UserDefaults.standard
    private var suppressVolumeWrite = false

    private var savedID: UUID? {
        get { defaults.string(forKey: "peripheralID").flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: "peripheralID") }
    }
    private var mac: String? {
        get { defaults.string(forKey: "mac") }
        set { defaults.set(newValue, forKey: "mac") }
    }

    override init() {
        super.init()
        if let n = defaults.string(forKey: "name") { name = n }
        cm = CBCentralManager(delegate: self, queue: .main)
        speakerAudioPresent = Audio.device(named: name) != nil
        if !speakerAudioPresent { recordOtherOutput() }
        Audio.observe { [weak self] in self?.audioTopologyChanged() }
        poll = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.send([0xAA, 0x11, 0x00])
            self?.refreshAudio()
        }
        refreshAudio()
    }

    // MARK: BLE discovery / connection

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn: findPeripheral()
        case .unauthorized: status = "Bluetooth permission denied (System Settings → Privacy → Bluetooth)"
        case .poweredOff: status = "Bluetooth is off"
        default: status = "Bluetooth unavailable"
        }
    }

    private func findPeripheral() {
        guard cm.state == .poweredOn, peripheral == nil || peripheral?.state == .disconnected else { return }
        if let id = savedID, let p = cm.retrievePeripherals(withIdentifiers: [id]).first {
            connect(p); return
        }
        if let p = cm.retrieveConnectedPeripherals(withServices: [SVC]).first {
            connect(p); return
        }
        status = "Searching… (turn the speaker on)"
        cm.scanForPeripherals(withServices: nil, options: nil)
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData a: [String: Any], rssi: NSNumber) {
        let mfg = (a[CBAdvertisementDataManufacturerDataKey] as? Data).map { [UInt8]($0.prefix(2)) }
        let svcs = a[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        if mfg == HARMAN_COMPANY_ID || svcs.contains(SVC) {
            c.stopScan()
            connect(p)
        }
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        status = "Connecting…"
        cm.connect(p, options: nil)
        connectTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let p = self.peripheral, p.state != .connected else { return }
            self.cm.cancelPeripheralConnection(p)
            self.peripheral = nil
            self.savedID = nil
            self.findPeripheral()
        }
        connectTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        connectTimeout?.cancel()
        p.discoverServices([SVC])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        retryLater()
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        linked = false
        writeChar = nil
        status = "Speaker disconnected"
        retryLater()
    }

    private func retryLater() {
        peripheral = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.findPeripheral() }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == SVC }) else {
            // Not a JBL control endpoint; forget it and keep looking.
            savedID = nil
            cm.cancelPeripheralConnection(p)
            return
        }
        p.discoverCharacteristics([NOTIFY, WRITE], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            if ch.uuid == NOTIFY { p.setNotifyValue(true, for: ch) }
            if ch.uuid == WRITE { writeChar = ch }
        }
        guard writeChar != nil else { return }
        savedID = p.identifier
        linked = true
        status = "Connected"
        buf.removeAll()
        // The speaker reports ATT error 10 on the CCCD write but notifies anyway; just query.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.send([0xAA, 0x11, 0x00])
            self?.send([0xAA, 0x41, 0x00])
            self?.send([0xAA, 0x6C, 0x01, 0x00])
        }
    }

    private func send(_ bytes: [UInt8]) {
        guard let p = peripheral, let w = writeChar, p.state == .connected else { return }
        p.writeValue(Data(bytes), for: w, type: .withResponse)
    }

    // MARK: Frame parsing

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == NOTIFY, let v = ch.value else { return }
        buf += [UInt8](v)
        if buf.count > 4096 { buf.removeAll() }
        while buf.count >= 3 {
            if buf[0] != 0xAA { buf.removeFirst(); continue }
            let cmd = buf[1]
            let wide = [0x92, 0x96, 0x97, 0x98, 0x99].contains(cmd)
            let hdr = wide ? 4 : 3
            guard buf.count >= hdr else { return }
            let len = wide ? Int(buf[2]) << 8 | Int(buf[3]) : Int(buf[2])
            guard buf.count >= hdr + len else { return }
            let payload = Array(buf[hdr..<hdr + len])
            buf.removeFirst(hdr + len)
            handle(cmd, payload)
        }
    }

    private func handle(_ cmd: UInt8, _ p: [UInt8]) {
        switch cmd {
        case 0x12 where p.count >= 3:
            let token = p[1]
            let rest = Array(p[2...])
            if token & 0x80 != 0 {
                let n = Int(rest[0])
                let str = String(decoding: rest.dropFirst().prefix(n), as: UTF8.self)
                if token == 0xC1 { name = str; defaults.set(str, forKey: "name") }
                return
            }
            switch token {
            case 0x42: productID = rest.map { String(format: "%02X", $0) }.joined()
            case 0x44:
                battery = Int(rest[0] & 0x7F); charging = rest[0] & 0x80 != 0
                checkBatteryAlerts()
            case 0x48 where rest.count == 6:
                mac = rest.map { String(format: "%02x", $0) }.joined(separator: "-")
                refreshAudio()
            default: break
            }
        case 0x42:
            firmware = p.map(String.init).joined(separator: ".")
        case 0x6D where p.count >= 2:
            activePreset = p[1]
            var i = 2
            for _ in 0..<Int(p[0]) {
                guard i + 2 <= p.count else { break }
                let id = p[i], n = Int(p[i + 1])
                i += 2
                guard i + n * 2 <= p.count else { break }
                if id == PRESET_CUSTOM {
                    for b in 0..<n {
                        let band = Int(p[i + b * 2]), val = Int8(bitPattern: p[i + b * 2 + 1])
                        if (1...3).contains(band) { custom[band - 1] = Double(val) }
                    }
                }
                i += n * 2
            }
        case 0x00 where p.count >= 2 && p[0] == 0x6E:
            send([0xAA, 0x6C, 0x01, 0x00])
        default:
            break
        }
    }

    // MARK: EQ

    func selectSignature() {
        activePreset = PRESET_SIGNATURE
        send([0xAA, 0x6E, 0x08, PRESET_SIGNATURE, 0x03, 0x01, 0, 0x02, 0, 0x03, 0])
    }

    var customInts: [Int] { custom.map { Int($0.rounded()) } }

    func apply(_ p: Profile) {
        custom = p.bands.map(Double.init)
        applyCustom()
    }

    func applyCustom() {
        activePreset = PRESET_CUSTOM
        let v = custom.map { UInt8(bitPattern: Int8(clamping: Int($0.rounded()))) }
        send([0xAA, 0x6E, 0x08, PRESET_CUSTOM, 0x03, 0x01, v[0], 0x02, v[1], 0x03, v[2]])
    }

    func refreshInfo() {
        send([0xAA, 0x11, 0x00])
        send([0xAA, 0x6C, 0x01, 0x00])
        refreshAudio()
    }

    // MARK: Classic Bluetooth (audio link)

    private func btDevice() -> IOBluetoothDevice? {
        if let m = mac, let d = IOBluetoothDevice(addressString: m) { return d }
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        return paired.first { ($0.name ?? "") == name }
    }

    func toggleAudio() {
        guard let d = btDevice() else { status = "Speaker not paired with this Mac"; return }
        audioBusy = true
        if d.isConnected() {
            d.closeConnection()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.audioBusy = false; self?.refreshAudio()
            }
        } else {
            d.openConnection(self)
        }
    }

    @objc func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        // The CoreAudio device shows up a moment after the ACL link; route audio to it once it does.
        var tries = 0
        func check() {
            tries += 1
            refreshAudio()
            if let id = Audio.device(named: name) {
                Audio.setDefaultOutput(id)
                refreshAudio()
                audioBusy = false
            } else if tries < 10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { check() }
            } else {
                audioBusy = false
            }
        }
        check()
    }

    func useAsOutput() {
        if let id = Audio.device(named: name) { Audio.setDefaultOutput(id) }
        refreshAudio()
    }

    func refreshAudio() {
        audioConnected = btDevice()?.isConnected() ?? false
        guard let id = Audio.device(named: name) else {
            isOutput = false; hasVolume = false; return
        }
        isOutput = Audio.defaultOutput() == id
        if let v = Audio.volume(id) {
            hasVolume = true
            suppressVolumeWrite = true
            volume = Double(v)
            DispatchQueue.main.async { self.suppressVolumeWrite = false }
        } else {
            hasVolume = false
        }
    }

    // MARK: Restore previous output when the speaker goes away

    private var speakerAudioPresent = false

    private var lastOtherOutputUID: String? {
        get { defaults.string(forKey: "lastOtherOutputUID") }
        set { defaults.set(newValue, forKey: "lastOtherOutputUID") }
    }

    private func recordOtherOutput() {
        let cur = Audio.defaultOutput()
        if cur != Audio.device(named: name), let uid = Audio.uid(cur) { lastOtherOutputUID = uid }
    }

    private func audioTopologyChanged() {
        let present = Audio.device(named: name) != nil
        if present {
            // User picked another output while the speaker is around: remember it.
            recordOtherOutput()
        } else if speakerAudioPresent {
            // Speaker just disappeared. Put audio back where it was before.
            if pref("restoreOutput"), let uid = lastOtherOutputUID, let id = Audio.device(uid: uid) {
                Audio.setDefaultOutput(id)
            }
        } else {
            recordOtherOutput()
        }
        speakerAudioPresent = present
        refreshAudio()
    }

    // MARK: Battery notifications

    private var lowAlerted = false
    private var fullAlerted = false
    private var wasCharging = false

    private func checkBatteryAlerts() {
        guard let b = battery else { return }
        defer { wasCharging = charging }
        guard pref("batteryAlerts") else { return }
        if !charging && b <= 20 && !lowAlerted {
            lowAlerted = true
            Notify.post("\(name) battery low", "\(b)% left. Time to plug it in.")
        }
        if charging || b > 25 { lowAlerted = false }
        if b >= 100 && (charging || wasCharging) && !fullAlerted {
            fullAlerted = true
            Notify.post("\(name) fully charged", "Battery is at 100%.")
        }
        if b < 95 { fullAlerted = false }
    }

    private func pref(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }

    // MARK: Profile cycling (hotkeys) + menu bar flash

    @Published var flash: String?
    private var flashWork: DispatchWorkItem?

    func showFlash(_ text: String) {
        flash = text
        flashWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.flash = nil }
        flashWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    func cycleProfile(_ store: ProfileStore, by step: Int) {
        guard linked, !store.profiles.isEmpty else { showFlash("Speaker not linked"); return }
        let list = store.profiles
        let cur = activePreset == PRESET_CUSTOM ? list.firstIndex { $0.bands == customInts } : nil
        let next = cur.map { ($0 + step + list.count) % list.count } ?? (step > 0 ? 0 : list.count - 1)
        apply(list[next])
        showFlash(list[next].name)
    }

    func toggleSignature() {
        guard linked else { showFlash("Speaker not linked"); return }
        if activePreset == PRESET_CUSTOM { selectSignature(); showFlash("JBL Signature") }
        else { applyCustom(); showFlash("Custom EQ") }
    }

    func volumeChanged() {
        guard !suppressVolumeWrite, let id = Audio.device(named: name) else { return }
        Audio.setVolume(id, Float(volume))
    }
}

// MARK: EQ profiles (stored locally; applied by writing the speaker's custom EQ slot)

struct Profile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var bands: [Int]   // bass, mid, treble in -6...6
}

final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [Profile] = []
    private let key = "profiles"

    static let defaults: [Profile] = [
        Profile(name: "Flat", bands: [0, 0, 0]),
        Profile(name: "Bass Boost", bands: [5, 0, 1]),
        Profile(name: "Voice", bands: [-3, 3, 2]),
        Profile(name: "Late Night", bands: [-4, 1, 0]),
        Profile(name: "Outdoor", bands: [3, 1, 3]),
        Profile(name: "Bright", bands: [0, 1, 4]),
    ]

    init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let p = try? JSONDecoder().decode([Profile].self, from: d) {
            profiles = p
        } else {
            profiles = Self.defaults
        }
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(profiles), forKey: key)
    }

    func add(_ name: String, _ bands: [Int]) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        if let i = profiles.firstIndex(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) {
            profiles[i].bands = bands
        } else {
            profiles.append(Profile(name: n, bands: bands))
        }
        save()
    }

    func update(_ p: Profile, bands: [Int]) {
        guard let i = profiles.firstIndex(where: { $0.id == p.id }) else { return }
        profiles[i].bands = bands; save()
    }

    func delete(_ p: Profile) { profiles.removeAll { $0.id == p.id }; save() }

    func restoreDefaults() { profiles = Self.defaults; save() }
}

// MARK: Notifications

final class Notify: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notify()

    static func setup() {
        let c = UNUserNotificationCenter.current()
        c.delegate = shared
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // Menu bar apps count as "foreground"; show banners anyway.
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

// MARK: Global hotkeys (Carbon; no Accessibility permission needed)

enum HotKeys {
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var refs: [EventHotKeyRef?] = []
    private static var installed = false

    static func register(id: UInt32, key: Int, mods: Int, _ handler: @escaping () -> Void) {
        if !installed {
            installed = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                DispatchQueue.main.async { HotKeys.handlers[hk.id]?() }
                return noErr
            }, 1, &spec, nil, nil)
        }
        handlers[id] = handler
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(key), UInt32(mods), EventHotKeyID(signature: OSType(0x424D_4258), id: id),
                            GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }
}

// MARK: CoreAudio helpers

enum Audio {
    private static func addr(_ sel: AudioObjectPropertySelector,
                             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func allDevices() -> [AudioDeviceID] {
        var a = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func string(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var cf: Unmanaged<CFString>?
        var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &cf) == noErr else { return nil }
        return cf?.takeRetainedValue() as String?
    }

    static func uid(_ id: AudioDeviceID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }

    static func device(uid: String) -> AudioDeviceID? {
        allDevices().first { self.uid($0) == uid && hasOutput($0) }
    }

    static func device(named name: String) -> AudioDeviceID? {
        allDevices().first { string($0, kAudioObjectPropertyName) == name && hasOutput($0) }
    }

    /// Calls `handler` on the main queue when the device list or the default output changes.
    static func observe(_ handler: @escaping () -> Void) {
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var a = addr(sel)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { _, _ in handler() }
        }
    }

    private static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var a = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr && size > 0
    }

    static func defaultOutput() -> AudioDeviceID {
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }

    static func setDefaultOutput(_ id: AudioDeviceID) {
        var id = id
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
            var a = addr(sel)
            AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil,
                                       UInt32(MemoryLayout<AudioDeviceID>.size), &id)
        }
    }

    static func volume(_ id: AudioDeviceID) -> Float? {
        var a = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(id, &a) else { return nil }
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    static func setVolume(_ id: AudioDeviceID, _ v: Float) {
        var a = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        var v = Float32(max(0, min(1, v)))
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }
}

// MARK: UI

struct GlassCard<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title.uppercased())
                    .font(.caption2.weight(.semibold))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
            }
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

struct GlassChip: View {
    let label: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        if active {
            Button(action: action) { Text(label).lineLimit(1).frame(maxWidth: .infinity) }
                .buttonStyle(.glassProminent)
        } else {
            Button(action: action) { Text(label).lineLimit(1).frame(maxWidth: .infinity) }
                .buttonStyle(.glass)
        }
    }
}

struct MenuView: View {
    @ObservedObject var s: Speaker
    @ObservedObject var store: ProfileStore
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var newProfile = ""
    @State private var showSettings = false
    @AppStorage("batteryAlerts") private var batteryAlerts = true
    @AppStorage("restoreOutput") private var restoreOutput = true

    func saveProfile() {
        store.add(newProfile, s.customInts)
        newProfile = ""
    }

    var batteryTint: Color {
        guard let b = s.battery else { return .gray }
        if s.charging { return .green }
        return b <= 20 ? .red : b <= 40 ? .orange : .green
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                header
                audioCard
                eqCard
                profilesCard
                settingsCard
                footer
            }
        }
        .padding(12)
        .frame(width: 330)
        .onAppear { s.refreshInfo() }
    }

    // MARK: Sections

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "hifispeaker.fill")
                .font(.system(size: 22))
                .frame(width: 46, height: 46)
                .glassEffect(.regular.tint(.accentColor.opacity(0.35)), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.name).font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(s.linked ? .green : .orange).frame(width: 6, height: 6)
                    Text(s.linked ? (s.audioConnected ? "Connected · playing here" : "Linked · audio off")
                                  : s.status)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let b = s.battery {
                ZStack {
                    Gauge(value: Double(b), in: 0...100) { EmptyView() }
                        .gaugeStyle(.accessoryCircularCapacity)
                        .tint(batteryTint)
                        .scaleEffect(0.8)
                    VStack(spacing: 0) {
                        if s.charging { Image(systemName: "bolt.fill").font(.system(size: 8)) }
                        Text("\(b)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    }
                }
                .frame(width: 44, height: 44)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    var audioCard: some View {
        GlassCard(title: "Audio") {
            HStack {
                Button {
                    s.toggleAudio()
                } label: {
                    Label(s.audioConnected ? "Disconnect" : "Connect",
                          systemImage: s.audioConnected ? "bolt.horizontal.circle" : "bolt.horizontal.circle.fill")
                }
                .buttonStyle(.glass)
                .disabled(s.audioBusy)
                if s.audioBusy { ProgressView().controlSize(.small) }
                Spacer()
                if s.audioConnected {
                    if s.isOutput {
                        Label("Output", systemImage: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Use as output") { s.useAsOutput() }.buttonStyle(.glass)
                    }
                }
            }
            if s.hasVolume {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                    Slider(value: $s.volume, in: 0...1)
                        .onChange(of: s.volume) { _, _ in s.volumeChanged() }
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                }
            }
        }
    }

    var eqCard: some View {
        GlassCard(title: "Equalizer") {
            HStack(spacing: 8) {
                GlassChip(label: "JBL Signature", active: s.activePreset != PRESET_CUSTOM) { s.selectSignature() }
                GlassChip(label: "Custom", active: s.activePreset == PRESET_CUSTOM) { s.applyCustom() }
            }
            ForEach(0..<3, id: \.self) { i in
                HStack {
                    Text(["Bass", "Mid", "Treble"][i]).font(.callout).frame(width: 46, alignment: .leading)
                    Slider(value: $s.custom[i], in: -6...6, step: 1) { editing in
                        if !editing { s.applyCustom() }
                    }
                    Text(String(format: "%+.0f", s.custom[i]))
                        .font(.callout.monospacedDigit())
                        .frame(width: 26, alignment: .trailing)
                }
            }
        }
        .disabled(!s.linked)
    }

    var profilesCard: some View {
        GlassCard(title: "Profiles") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(store.profiles) { p in
                    GlassChip(label: p.name,
                              active: s.activePreset == PRESET_CUSTOM && s.customInts == p.bands) { s.apply(p) }
                        .help(p.bands.map { String(format: "%+d", $0) }.joined(separator: " / "))
                        .contextMenu {
                            Button("Update with current sliders") { store.update(p, bands: s.customInts) }
                            Button("Delete", role: .destructive) { store.delete(p) }
                        }
                }
            }
            .disabled(!s.linked)
            HStack(spacing: 6) {
                TextField("Save current as…", text: $newProfile)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .onSubmit(saveProfile)
                Button(action: saveProfile) { Image(systemName: "plus") }
                    .buttonStyle(.glass)
                    .disabled(newProfile.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    var settingsCard: some View {
        GlassCard {
            Button {
                withAnimation(.snappy) { showSettings.toggle() }
            } label: {
                HStack {
                    Text("SETTINGS & SHORTCUTS")
                        .font(.caption2.weight(.semibold)).tracking(0.8)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(showSettings ? 90 : 0))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showSettings {
                Toggle("Battery alerts (low 20% / full)", isOn: $batteryAlerts)
                Toggle("Restore previous output on disconnect", isOn: $restoreOutput)
                Toggle("Open at login", isOn: $loginItem)
                    .onChange(of: loginItem) { _, on in
                        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                        catch { loginItem = SMAppService.mainApp.status == .enabled }
                    }
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    GridRow { Text("⌃⌥B").monospaced(); Text("Next profile") }
                    GridRow { Text("⌃⌥⇧B").monospaced(); Text("Previous profile") }
                    GridRow { Text("⌃⌥S").monospaced(); Text("Signature ↔ Custom") }
                    GridRow { Text("⌃⌥C").monospaced(); Text("Connect / disconnect audio") }
                }
                .font(.caption).foregroundStyle(.secondary)
                Button("Restore built-in profiles") { store.restoreDefaults() }
                    .buttonStyle(.glass).controlSize(.small)
            }
        }
    }

    var footer: some View {
        HStack {
            Text([s.productID.isEmpty ? nil : "PID \(s.productID)",
                  s.firmware.isEmpty ? nil : "FW \(s.firmware)"].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2).foregroundStyle(.tertiary)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.glass).controlSize(.small)
        }
        .padding(.horizontal, 4)
    }
}

@main
struct BoomboxBarApp: App {
    private let speaker = Speaker()
    private let store = ProfileStore()

    init() {
        Notify.setup()
        let (s, p) = (speaker, store)
        let ctrlOpt = controlKey | optionKey
        HotKeys.register(id: 1, key: kVK_ANSI_B, mods: ctrlOpt) { s.cycleProfile(p, by: 1) }
        HotKeys.register(id: 2, key: kVK_ANSI_B, mods: ctrlOpt | shiftKey) { s.cycleProfile(p, by: -1) }
        HotKeys.register(id: 3, key: kVK_ANSI_S, mods: ctrlOpt) { s.toggleSignature() }
        HotKeys.register(id: 4, key: kVK_ANSI_C, mods: ctrlOpt) {
            s.showFlash(s.audioConnected ? "Disconnecting…" : "Connecting…")
            s.toggleAudio()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView(s: speaker, store: store)
        } label: {
            BarLabel(s: speaker)
        }
        .menuBarExtraStyle(.window)
    }
}

struct BarLabel: View {
    @ObservedObject var s: Speaker

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: s.linked ? "hifispeaker.fill" : "hifispeaker")
            if let f = s.flash {
                Text(f)
            } else if let b = s.battery, s.linked {
                Text(s.charging ? "\(b)%⚡︎" : "\(b)%")
            }
        }
    }
}
