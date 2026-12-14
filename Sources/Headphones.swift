// Talks to the headphones over a Bluetooth RFCOMM channel (IOBluetooth).
// Everything runs on the main thread: IOBluetooth delivers its callbacks on
// the main run loop, and the class is @MainActor.

import Foundation
import IOBluetooth

enum ListeningMode: String {
    case standard, backgroundMusic, cinema

    var title: String {
        switch self {
        case .standard: return tr("Standard", "Стандарт")
        case .backgroundMusic: return tr("Background Music", "Фоновая музыка")
        case .cinema: return tr("Cinema", "Кино")
        }
    }
}

enum NoiseMode {
    case noiseCancelling, ambient, off

    var title: String {
        switch self {
        case .noiseCancelling: return tr("Noise Cancelling", "Шумоподавление")
        case .ambient: return tr("Ambient Sound", "Окружающий звук")
        case .off: return tr("Off", "Выключено")
        }
    }
}

extension NoiseState {
    var mode: NoiseMode { !enabled ? .off : (ambient ? .ambient : .noiseCancelling) }
}

/// Everything the menu shows, read in one go while the channel is open.
struct HeadphoneStatus {
    var listening: ListeningMode?
    var battery: Int?
    var charging = false
    var noise: NoiseState?
    var noiseCancellingSupported = true
    var readAt = Date()
}

struct HeadphonesError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
final class Headphones: NSObject, IOBluetoothRFCOMMChannelDelegate {
    /// Name of the headphones as shown in macOS Bluetooth settings.
    /// Matching is by substring, so a renamed device still matches if it
    /// keeps "1000XM6"; otherwise any connected device with Sony's service is used.
    var preferredNameFragment = "1000XM6"

    private(set) var deviceName: String?

    private var channel: IOBluetoothRFCOMMChannel?
    private var openContinuation: CheckedContinuation<Void, Error>?
    private var rxBuffer: [UInt8] = []
    private var inbox: [[UInt8]] = []
    private var sendSequence: UInt8 = 0
    private var ackWaiter: (id: Int, cont: CheckedContinuation<Void, Never>)?
    private var ackArrived = false
    private var replyWaiter: (id: Int, match: ([UInt8]) -> Bool, cont: CheckedContinuation<[UInt8]?, Never>)?
    private var waiterCounter = 0
    private var openAttempt = 0
    private var busy = false
    /// True while the menu is open: the channel stays open between exchanges.
    private var holding = false

    /// Called when the headphones report a change on their own (listening
    /// mode, noise control or battery) while the channel is held open.
    var onChange: (() -> Void)?

    // Learned on connect.
    private var bgmType: UInt8? = nil
    private var cinemaSupported = true
    private var bgmRoomSize: UInt8 = 0x00
    private var batteryType: UInt8? = nil
    private var noiseType: UInt8? = nil

    var log: (String) -> Void = { NSLog("[SonyMode] %@", $0) }

    /// Finds Sony's control service among the device's cached SDP records by
    /// comparing the 128-bit UUIDs in each record's ServiceClassIDList (0x0001).
    /// This avoids building an IOBluetoothSDPUUID ourselves: its byte-based
    /// initializer clashes with NSData's in Swift.
    private static func sonyRecord(on device: IOBluetoothDevice) -> IOBluetoothSDPServiceRecord? {
        let records = (device.services as? [IOBluetoothSDPServiceRecord]) ?? []
        for record in records {
            guard let list = record.getAttributeDataElement(0x0001) else { continue }
            let elements = (list.getArrayValue() as? [IOBluetoothSDPDataElement]) ?? [list]
            for element in elements {
                guard let uuid = element.getUUIDValue() else { continue }
                if [UInt8](Data(referencing: uuid)) == MDR.serviceUUIDv2 { return record }
            }
        }
        return nil
    }

    // MARK: Public API

    /// Reads listening mode, battery and noise control in one short session.
    func readStatus() async throws -> HeadphoneStatus {
        try await withSession { try await self.currentStatus() }
    }

    /// Changes noise control: reads the current setting, applies `change`
    /// and writes it back, keeping the fields that `change` leaves alone.
    func setNoise(_ change: @escaping (inout NoiseState) -> Void) async throws -> HeadphoneStatus {
        try await withSession {
            guard let type = self.noiseType else {
                throw HeadphonesError(tr("The headphones didn't report support for noise control.", "Наушники не сообщили, что поддерживают управление шумоподавлением."))
            }
            guard var noise = try await self.readNoise(type) else {
                throw HeadphonesError(tr("The headphones didn't answer the noise control request.", "Наушники не ответили на запрос шумоподавления."))
            }
            change(&noise)
            if type == 0x22 { noise.ambient = true }
            guard let payload = MDR.setNoise(type, noise) else {
                throw HeadphonesError(tr("Unknown noise control type.", "Неизвестный тип шумоподавления."))
            }
            let target = noise
            for attempt in 1...2 {
                self.log("noise -> enabled=\(target.enabled) ambient=\(target.ambient) voice=\(target.focusOnVoice) level=\(target.level), attempt \(attempt)")
                try await self.send(payload)
                if try await self.waitForNoise(type, target) { break }
                if attempt == 2 { self.log("noise change not confirmed") }
            }
            return try await self.currentStatus()
        }
    }

    /// Switches to `target` and returns what the headphones report afterwards.
    func setMode(_ target: ListeningMode) async throws -> HeadphoneStatus {
        try await withSession {
            var bgmOn = false
            var cinemaOn = false
            if let t = self.bgmType { bgmOn = try await self.readOn(type: t) ?? false }
            if self.cinemaSupported { cinemaOn = try await self.readOn(type: MDR.typeCinema) ?? false }

            switch target {
            case .standard:
                if cinemaOn { try await self.turnCinema(false) }
                if bgmOn, let t = self.bgmType { try await self.turnBGM(type: t, false) }
            case .cinema:
                guard self.cinemaSupported else { throw HeadphonesError(tr("The headphones didn't report support for Cinema mode.", "Наушники не сообщили, что поддерживают режим «Кино».")) }
                if !cinemaOn {
                    // Turn the other mode off first and wait until the
                    // headphones confirm it, then check and switch.
                    if bgmOn, let t = self.bgmType { try await self.turnBGM(type: t, false) }
                    try await self.checkAvailable(type: MDR.typeCinema, name: tr("Cinema", "Кино"))
                    try await self.turnCinema(true)
                }
            case .backgroundMusic:
                guard let t = self.bgmType else { throw HeadphonesError(tr("The headphones didn't report support for Background Music.", "Наушники не сообщили, что поддерживают «Фоновую музыку».")) }
                if !bgmOn {
                    if cinemaOn { try await self.turnCinema(false) }
                    try await self.checkAvailable(type: t, name: tr("Background Music", "Фоновая музыка"))
                    try await self.turnBGM(type: t, true)
                }
            }
            return try await self.currentStatus()
        }
    }

    /// Opens the channel, reads everything and keeps the channel open, so
    /// changes made on the headphones or the phone show up at once.
    /// Call `stopWatching()` to let go of it.
    func startWatching() async throws -> HeadphoneStatus {
        holding = true
        do {
            return try await withSession { try await self.currentStatus() }
        } catch {
            holding = false
            if !busy { disconnect() }
            throw error
        }
    }

    /// Closes the held channel. If an exchange is still running, it closes
    /// the channel itself when it ends.
    func stopWatching() {
        holding = false
        if !busy { disconnect() }
    }

    func disconnect() {
        if let ch = channel {
            _ = ch.setDelegate(nil)
            _ = ch.close()
        }
        channel = nil
        rxBuffer = []
        inbox = []
        log("channel closed")
    }

    // MARK: Session handling

    /// Opens the channel (unless it is held open), runs `body` and closes the
    /// channel straight away on every path unless it is being held. The
    /// headphones serve one control app at a time, so holding the channel
    /// keeps the phone's Sony app out: that only happens while the menu is open.
    private func withSession<T>(_ body: () async throws -> T) async throws -> T {
        while busy { try await Task.sleep(nanoseconds: 50_000_000) }
        busy = true
        defer {
            if !holding { disconnect() }
            busy = false
        }
        if channel == nil { try await open() }
        return try await body()
    }

    private func findDevice() throws -> IOBluetoothDevice {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let connected = paired.filter { $0.isConnected() }
        if let d = connected.first(where: { ($0.name ?? "").contains(preferredNameFragment) }) { return d }
        if let d = connected.first(where: { Self.sonyRecord(on: $0) != nil }) { return d }
        if paired.contains(where: { ($0.name ?? "").contains(preferredNameFragment) }) {
            throw HeadphonesError(tr("The headphones are paired with this Mac but not connected. Connect them from the Bluetooth menu.", "Наушники сопряжены с маком, но сейчас не подключены к нему. Подключите их в меню Bluetooth."))
        }
        throw HeadphonesError(tr("WH-1000XM6 not found among this Mac's Bluetooth devices. Connect the headphones to the Mac first.", "Не нашёл WH-1000XM6 среди устройств Bluetooth этого мака. Сначала подключите наушники к маку."))
    }

    private func open() async throws {
        let device = try findDevice()
        deviceName = device.name
        log("using device \(device.name ?? "?") \(device.addressString ?? "")")

        var record = Self.sonyRecord(on: device)
        if record == nil {
            // The service list may not be cached yet: ask the device and wait a bit.
            log("service record missing, running SDP query")
            _ = device.performSDPQuery(nil)
            for _ in 0..<20 where record == nil {
                try await Task.sleep(nanoseconds: 250_000_000)
                record = Self.sonyRecord(on: device)
            }
        }
        guard let record else {
            throw HeadphonesError(tr("The headphones have no Sony control service. They may be a different model or have old firmware.", "У наушников не нашлась служба управления Sony. Возможно, это другая модель или старая прошивка."))
        }
        var channelID: BluetoothRFCOMMChannelID = 0
        guard record.getRFCOMMChannelID(&channelID) == kIOReturnSuccess else {
            throw HeadphonesError(tr("Couldn't get the RFCOMM channel number.", "Не удалось получить номер канала RFCOMM."))
        }
        log("RFCOMM channel id \(channelID)")

        rxBuffer = []
        inbox = []
        sendSequence = 0
        var newChannel: IOBluetoothRFCOMMChannel? = nil
        openAttempt += 1
        let attempt = openAttempt
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.openContinuation = cont
            let result = device.openRFCOMMChannelAsync(&newChannel, withChannelID: channelID, delegate: self)
            if result != kIOReturnSuccess {
                self.openContinuation = nil
                cont.resume(throwing: HeadphonesError(String(format: tr("Couldn't open the Bluetooth channel (code 0x%08x). If the Sony app is open on your phone, close it and try again.", "Не удалось открыть канал Bluetooth (код 0x%08x). Если открыто приложение Sony на телефоне, закройте его и попробуйте ещё раз."), result)))
                return
            }
            // Give up after 6 s, and close the channel if it opens later.
            let pending = newChannel
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, self.openAttempt == attempt, let c = self.openContinuation else { return }
                self.openContinuation = nil
                if let pending {
                    _ = pending.setDelegate(nil)
                    _ = pending.close()
                }
                self.log("open timed out")
                c.resume(throwing: HeadphonesError(tr("The headphones didn't respond. Try again.", "Наушники не ответили. Попробуйте ещё раз.")))
            }
        }
        if channel == nil { channel = newChannel }

        // Handshake: protocol info, then the list of supported functions.
        guard try await request(MDR.getProtocolInfo(), timeout: 3, match: { $0.first == MDR.Cmd.connectRetProtocolInfo.rawValue }) != nil else {
            throw HeadphonesError(tr("The headphones didn't answer the handshake. Try again.", "Наушники не ответили на приветствие. Попробуйте ещё раз."))
        }
        if let reply = try await request(MDR.getSupportFunction(), timeout: 3, match: { $0.first == MDR.Cmd.connectRetSupportFunction.rawValue }),
           let funcs = MDR.parseSupportFunctions(reply) {
            if funcs.contains(MDR.funcBGMWithErrorCode) { bgmType = MDR.typeBGMWithErrorCode }
            else if funcs.contains(MDR.funcBGM) { bgmType = MDR.typeBGM }
            else { bgmType = nil }
            cinemaSupported = funcs.contains(MDR.funcCinema)
            if funcs.contains(MDR.funcBattery) { batteryType = 0x00 }
            else if funcs.contains(MDR.funcBatteryWithThreshold) { batteryType = 0x08 }
            else { batteryType = nil }
            if funcs.contains(MDR.funcNcAsmAdaptive) { noiseType = 0x19 }
            else if funcs.contains(MDR.funcNcAsmDual) { noiseType = 0x17 }
            else if funcs.contains(MDR.funcAmbientLevelOnly) { noiseType = 0x22 }
            else { noiseType = nil }
            log("functions: bgmType=\(String(describing: bgmType)) cinema=\(cinemaSupported) battery=\(String(describing: batteryType)) noise=\(String(describing: noiseType))")
        } else {
            // No list: fall back to what is known to work on WH-1000XM6.
            bgmType = MDR.typeBGM
            cinemaSupported = true
            // Battery and noise layouts differ between models: don't guess.
            batteryType = nil
            noiseType = nil
            log("no support-function reply, using defaults")
        }
    }

    // MARK: Status helpers

    private func currentStatus() async throws -> HeadphoneStatus {
        var status = HeadphoneStatus()
        status.listening = try await currentMode()
        if let type = batteryType {
            if let r = try await request(MDR.getBattery(type), timeout: 2, match: { MDR.isBatteryReply($0, type: type) }) {
                status.battery = Int(min(r[2], 100))
                status.charging = r[3] == 0x01
            } else {
                log("no battery reply")
            }
        }
        if let type = noiseType {
            status.noise = try await readNoise(type)
            status.noiseCancellingSupported = type != 0x22
        }
        status.readAt = Date()
        return status
    }

    private func readNoise(_ type: UInt8) async throws -> NoiseState? {
        guard let r = try await request(MDR.getNoise(type), timeout: 2, match: { MDR.isNoiseReply($0, type: type) }) else {
            log("no noise reply")
            return nil
        }
        return MDR.parseNoise(r, type: type)
    }

    // MARK: Mode helpers

    private func currentMode() async throws -> ListeningMode {
        if cinemaSupported, try await readOn(type: MDR.typeCinema) == true { return .cinema }
        if let t = bgmType, try await readOn(type: t) == true { return .backgroundMusic }
        return .standard
    }

    private func readOn(type: UInt8) async throws -> Bool? {
        guard let reply = try await request(MDR.getParam(type), timeout: 2, match: { MDR.isParamReply($0, type: type) }) else {
            log("no reply for param 0x\(String(type, radix: 16))")
            return nil
        }
        if (type == MDR.typeBGM || type == MDR.typeBGMWithErrorCode), reply.count >= 4 {
            bgmRoomSize = reply[3]
        }
        return MDR.paramIsOn(reply)
    }

    /// Switches Cinema and waits until the headphones report the new state.
    /// Sends the command once more if the first one was ignored.
    private func turnCinema(_ on: Bool) async throws {
        for attempt in 1...2 {
            log("cinema -> \(on ? "on" : "off"), attempt \(attempt)")
            try await send(MDR.setCinema(on))
            if try await waitUntil(type: MDR.typeCinema, is: on) { return }
        }
        log("cinema change not confirmed")
    }

    /// Switches Background Music and waits until the headphones report it.
    private func turnBGM(type: UInt8, _ on: Bool) async throws {
        for attempt in 1...2 {
            log("bgm -> \(on ? "on" : "off"), attempt \(attempt)")
            try await send(MDR.setBGM(type: type, enabled: on, roomSize: bgmRoomSize))
            if try await waitUntil(type: type, is: on) { return }
        }
        log("bgm change not confirmed")
    }

    /// Reads a mode's on/off state every 250 ms for up to 2.5 s.
    private func waitUntil(type: UInt8, is on: Bool) async throws -> Bool {
        for _ in 0..<10 {
            try await Task.sleep(nanoseconds: 250_000_000)
            if try await readOn(type: type) == on { return true }
        }
        return false
    }

    /// Reads noise control every 250 ms for up to 2.5 s until it matches.
    private func waitForNoise(_ type: UInt8, _ target: NoiseState) async throws -> Bool {
        for _ in 0..<10 {
            try await Task.sleep(nanoseconds: 250_000_000)
            guard let n = try await readNoise(type) else { continue }
            if n.enabled == target.enabled
                && (!target.enabled || n.ambient == target.ambient)
                && (!(target.enabled && target.ambient) || n.focusOnVoice == target.focusOnVoice) { return true }
        }
        return false
    }

    /// Asks the headphones right before switching a mode on: switching on a
    /// mode they report unavailable can make them restart.
    private func checkAvailable(type: UInt8, name: String) async throws {
        guard let reply = try await request(MDR.getStatus(type), timeout: 2, match: { MDR.isStatusReply($0, type: type) }) else {
            log("no status reply for 0x\(String(type, radix: 16)), going ahead")
            return
        }
        if MDR.statusIsAvailable(reply) == false {
            throw HeadphonesError(tr("The headphones won't turn on \(name) right now. This happens during a call, over LE Audio or with the voice assistant on.", "Наушники сейчас не дают включить «\(name)». Так бывает во время звонка, с LE Audio или с голосовым управлением."))
        }
    }

    // MARK: Low-level I/O

    /// Sends a T1 command and waits for its ACK (up to 1 s).
    private func send(_ payload: [UInt8]) async throws {
        guard let ch = channel else { throw HeadphonesError(tr("The Bluetooth channel is closed.", "Канал Bluetooth закрыт.")) }
        var frame = MDR.encode(type: .command1, sequence: sendSequence, payload: payload)
        sendSequence = 1 - sendSequence
        waiterCounter += 1
        let id = waiterCounter
        ackArrived = false
        let result = frame.withUnsafeMutableBytes { buf in
            ch.writeSync(buf.baseAddress, length: UInt16(buf.count))
        }
        guard result == kIOReturnSuccess else {
            throw HeadphonesError(String(format: tr("Bluetooth send failed (code 0x%08x).", "Ошибка отправки по Bluetooth (код 0x%08x)."), result))
        }
        if ackArrived { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.ackWaiter = (id, cont)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let w = self.ackWaiter, w.id == id else { return }
                self.ackWaiter = nil
                self.log("no ACK for \(payload.map { String(format: "%02X", $0) }.joined(separator: " "))")
                w.cont.resume()
            }
        }
    }

    /// Sends a command and waits for a reply matching `match`. Returns nil on timeout.
    private func request(_ payload: [UInt8], timeout: Double, match: @escaping ([UInt8]) -> Bool) async throws -> [UInt8]? {
        inbox.removeAll()
        try await send(payload)
        if let i = inbox.firstIndex(where: match) { return inbox.remove(at: i) }
        waiterCounter += 1
        let id = waiterCounter
        return await withCheckedContinuation { (cont: CheckedContinuation<[UInt8]?, Never>) in
            self.replyWaiter = (id, match, cont)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, let w = self.replyWaiter, w.id == id else { return }
                self.replyWaiter = nil
                w.cont.resume(returning: nil)
            }
        }
    }

    /// Messages the headphones send on their own when something changes.
    private static let changeNotifications: Set<UInt8> = [
        MDR.Cmd.audioNtfyParam.rawValue,   // listening mode
        MDR.Cmd.audioNtfyStatus.rawValue,  // listening mode availability
        MDR.ncAsmNtfyParam,                // noise control
        MDR.powerNtfyStatus,               // battery
    ]

    private func handleIncoming(_ bytes: [UInt8]) {
        rxBuffer += bytes
        for frame in MDR.extractFrames(from: &rxBuffer) {
            guard let msg = MDR.decode(frame: frame) else {
                log("bad frame: \(frame.map { String(format: "%02X", $0) }.joined(separator: " "))")
                continue
            }
            if msg.type == MDR.DataType.ack.rawValue {
                // The protocol takes the next sequence id from the ACK.
                sendSequence = msg.sequence
                ackArrived = true
                if let w = ackWaiter {
                    ackWaiter = nil
                    w.cont.resume()
                }
                continue
            }
            // Every command from the headphones must be acknowledged.
            if msg.type == MDR.DataType.command1.rawValue || msg.type == MDR.DataType.command2.rawValue {
                var ack = MDR.encode(type: .ack, sequence: 1 - msg.sequence, payload: [])
                if let ch = channel {
                    _ = ack.withUnsafeMutableBytes { buf in ch.writeSync(buf.baseAddress, length: UInt16(buf.count)) }
                }
            }
            guard msg.type == MDR.DataType.command1.rawValue else { continue }
            if let w = replyWaiter, w.match(msg.payload) {
                replyWaiter = nil
                w.cont.resume(returning: msg.payload)
            } else {
                inbox.append(msg.payload)
                if inbox.count > 64 { inbox.removeFirst(inbox.count - 64) }
                if holding, let first = msg.payload.first, Self.changeNotifications.contains(first) {
                    log("change notification 0x\(String(first, radix: 16))")
                    onChange?()
                }
            }
        }
    }

    // MARK: IOBluetoothRFCOMMChannelDelegate (called on the main run loop)

    @objc(rfcommChannelOpenComplete:status:)
    nonisolated func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            guard let cont = openContinuation else {
                // Opened after we gave up: release it at once.
                if error == kIOReturnSuccess, rfcommChannel !== channel {
                    _ = rfcommChannel.setDelegate(nil)
                    _ = rfcommChannel.close()
                }
                return
            }
            openContinuation = nil
            if error == kIOReturnSuccess {
                channel = rfcommChannel
                log("channel open, MTU \(rfcommChannel.getMTU())")
                cont.resume()
            } else {
                cont.resume(throwing: HeadphonesError(String(format: tr("The headphones didn't open the control channel (code 0x%08x). If the Sony app is open on your phone, close it and try again.", "Наушники не открыли канал управления (код 0x%08x). Если открыто приложение Sony на телефоне, закройте его и попробуйте ещё раз."), error)))
            }
        }
    }

    @objc(rfcommChannelData:data:length:)
    nonisolated func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer, dataLength > 0 else { return }
        let bytes = Array(UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        MainActor.assumeIsolated {
            handleIncoming(bytes)
        }
    }

    @objc(rfcommChannelClosed:)
    nonisolated func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        MainActor.assumeIsolated {
            if rfcommChannel === channel {
                channel = nil
                log("channel closed by headphones")
            }
            if let cont = openContinuation {
                openContinuation = nil
                cont.resume(throwing: HeadphonesError(tr("The headphones closed the control channel.", "Наушники закрыли канал управления.")))
            }
            if let w = ackWaiter { ackWaiter = nil; w.cont.resume() }
            if let w = replyWaiter { replyWaiter = nil; w.cont.resume(returning: nil) }
        }
    }
}
