import Foundation
import UIKit
import Capacitor
import CoreBluetooth

@objc(MeshBlePlugin)
public class MeshBlePlugin: CAPPlugin, CAPBridgedPlugin, CBCentralManagerDelegate, CBPeripheralManagerDelegate, CBPeripheralDelegate {
    public let identifier = "MeshBlePlugin"
    public let jsName = "MeshBle"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "broadcast", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "send", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setKeepaliveFrame", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getStatus", returnType: CAPPluginReturnPromise)
    ]

    private let eventFrame = "frame"
    private let eventPeer = "peer"
    private let eventStatus = "status"
    private let broadcastPeer = "*"
    private let frameCharacteristicUUID = CBUUID(string: "29B8D9F3-2C2B-4ED1-A12C-7401E5B7B37F")

    private let wideFrameCharacteristicUUID = CBUUID(string: "29B8D9F3-2C2B-4ED1-A12C-7401E5B7B382")
    private let maxPendingEnvelopes = 16
    private let wideReassemblyLimit: TimeInterval = 300
    private var maxEnvelopeBytes = 8192
    private var initialHops = 0
    private var maxSeenIds = 512
    private var reassemblyTtl: TimeInterval = 30

    // Every CoreBluetooth callback AND every Capacitor bridge call runs on this one
    // serial queue, so the shared mutable state (writeQueues, peripherals, reassembly,
    // counters…) is never touched from two threads at once. Previously CB ran on the
    // main thread (queue: nil) while bridge send/broadcast ran on a background queue —
    // a data race that corrupted a Swift COW buffer mid-handshake and crashed the app
    // (EXC_BAD_ACCESS in swift_isUniquelyReferenced_nonNull_native).
    private let bleQueue = DispatchQueue(label: "dev.forgesworn.meshble")

    private var centralManager: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
    private var serviceUUID: CBUUID?
    // The service UUIDs the SCANNER filters for. Always contains serviceUUID; a
    // product that rotates serviceUUID on a time window may add adjacent windows so
    // it still discovers a peer whose clock (or rotation boundary) sits a window
    // away. We ADVERTISE and host our GATT only under serviceUUID — this widens
    // discovery, never presence.
    private var scanUUIDs: [CBUUID] = []
    private var frameCharacteristic: CBMutableCharacteristic?

    private var room: String?
    private var selfId: String?
    private var running = false
    private var advertisingActive = false
    private var scanningActive = false
    private var pendingStartCall: CAPPluginCall?
    private var txFrames = 0
    private var txChunks = 0
    private var rxFrames = 0
    private var rxChunks = 0
    private var droppedFrames = 0
    private var relayedFrames = 0
    private var lastError: String?

    private var peripherals: [UUID: CBPeripheral] = [:]
    private var writableCharacteristics: [UUID: CBCharacteristic] = [:]
    private var writeQueues: [UUID: WriteQueue] = [:]
    private var writingPeripherals = Set<UUID>()

    private var inbound: [String: Reassembly] = [:]
    private var peerPeripheralIds: [String: UUID] = [:]
    private var seenIds = [String]()
    private var seenIdSet = Set<String>()

    // --- Background presence keepalive -------------------------------------
    // WKWebView suspends ALL JavaScript when the app backgrounds, so the JS
    // engine's presence beacons stop — peers age us out of their radar and the
    // observed field failure ("iOS drops the mesh the instant it backgrounds")
    // follows, even though CoreBluetooth itself keeps running under the
    // declared bluetooth background modes. Fix: the JS layer hands us its most
    // recent safe liveness frame; while the app is backgrounded a native timer
    // re-broadcasts it every few seconds. The host remains responsible for making
    // that frame signed, replay-safe and incapable of triggering a product action.
    private var keepaliveData: String?
    private var keepaliveTimer: DispatchSourceTimer?
    private let keepaliveIntervalSeconds: Double = 4

    public override func load() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    @objc private func appDidEnterBackground() {
        bleQueue.async { [self] in startKeepalive() }
    }

    @objc private func appWillEnterForeground() {
        bleQueue.async { [self] in stopKeepalive() }
    }

    @objc func setKeepaliveFrame(_ call: CAPPluginCall) {
        let data = call.getString("data", "")
        bleQueue.async { [self] in
            keepaliveData = data.isEmpty ? nil : data
            call.resolve()
        }
    }

    /// bleQueue only.
    private func startKeepalive() {
        guard running, keepaliveTimer == nil, keepaliveData != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + keepaliveIntervalSeconds, repeating: keepaliveIntervalSeconds)
        timer.setEventHandler { [weak self] in self?.broadcastKeepalive() }
        timer.resume()
        keepaliveTimer = timer
    }

    /// bleQueue only.
    private func stopKeepalive() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
    }

    /// bleQueue only.
    private func broadcastKeepalive() {
        guard running, let data = keepaliveData,
              let envelope = buildEnvelope(target: broadcastPeer, data: data),
              envelope.count <= maxEnvelopeBytes else { return }
        _ = writeEnvelope(target: broadcastPeer, envelope: envelope)
        txFrames += 1
    }

    @objc func start(_ call: CAPPluginCall) {
        let nextRoom = call.getString("room", "")
        let nextSelfId = call.getString("selfId", "")
        let serviceUuidText = call.getString("serviceUuid", "")
        guard !nextRoom.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty,
              !nextSelfId.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty,
              UUID(uuidString: serviceUuidText) != nil else {
            call.unavailable("room, selfId and serviceUuid are required")
            return
        }

        bleQueue.async { [self] in
            stopRadio()

            room = nextRoom
            selfId = nextSelfId
            let service = CBUUID(string: serviceUuidText)
            serviceUUID = service
            scanUUIDs = parseScanUUIDs(call, self: service)
            initialHops = bounded(call.getInt("hops", 0), minimum: 0, maximum: 8)
            maxEnvelopeBytes = bounded(call.getInt("maxEnvelopeBytes", 8192), minimum: 256, maximum: 65_536)
            maxSeenIds = bounded(call.getInt("maxSeenIds", 512), minimum: 32, maximum: 8192)
            reassemblyTtl = TimeInterval(
                bounded(call.getInt("reassemblyTtlMs", 30_000), minimum: 1000, maximum: 300_000)
            ) / 1000
            pendingStartCall = call
            txFrames = 0
            txChunks = 0
            rxFrames = 0
            rxChunks = 0
            droppedFrames = 0
            relayedFrames = 0
            lastError = nil

            centralManager = CBCentralManager(delegate: self, queue: bleQueue)
            peripheralManager = CBPeripheralManager(delegate: self, queue: bleQueue)
            emitStatus()
            tryStartRadio()
        }
    }

    @objc func stop(_ call: CAPPluginCall) {
        bleQueue.async { [self] in
            stopRadio()
            call.resolve()
        }
    }

    @objc func broadcast(_ call: CAPPluginCall) {
        bleQueue.async { [self] in sendFrame(call, target: broadcastPeer) }
    }

    @objc func send(_ call: CAPPluginCall) {
        let peer = call.getString("peer", "")
        guard !peer.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty else {
            call.unavailable("peer is required")
            return
        }
        bleQueue.async { [self] in sendFrame(call, target: peer) }
    }

    @objc func getStatus(_ call: CAPPluginCall) {
        bleQueue.async { [self] in call.resolve(statusPayload()) }
    }

    deinit {
        stopRadio()
    }

    private func statusPayload() -> [String: Any] {
        let peerPayloads = peripherals.values.map { peripheral -> [String: Any] in
            let id = peripheral.identifier
            let peerIds = peerPeripheralIds
                .filter { $0.value == id }
                .map { $0.key }
                .sorted()
            let queued = writeQueues[id]?.count ?? 0
            return [
                "uuid": id.uuidString,
                "peerIds": peerIds,
                "connected": true,
                "writable": writableCharacteristics[id] != nil,
                "mtu": peripheral.maximumWriteValueLength(for: .withResponse),
                "queuedChunks": queued,
                "writing": writingPeripherals.contains(id)
            ]
        }
        let writableCount = peripherals.keys.filter { writableCharacteristics[$0] != nil }.count
        let queuedCount = writeQueues.reduce(0) { partial, entry in
            partial + entry.value.count + (writingPeripherals.contains(entry.key) ? 1 : 0)
        }
        return [
            "native": true,
            "platform": "ios",
            "supported": managerState(centralManager?.state) != "unsupported" && managerState(peripheralManager?.state) != "unsupported",
            "running": running,
            "bluetooth": bluetoothState(),
            "centralState": managerState(centralManager?.state),
            "peripheralState": managerState(peripheralManager?.state),
            "permissions": permissionState(),
            "missingPermissions": [] as [String],
            "room": room ?? NSNull(),
            "selfId": selfId ?? NSNull(),
            "serviceUuid": serviceUUID?.uuidString ?? NSNull(),
            "scanUuids": scanUUIDs.map { $0.uuidString },
            "advertising": advertisingActive,
            "scanning": scanningActive,
            "gattServer": frameCharacteristic != nil,
            "connectedPeers": peripherals.count,
            "writablePeers": writableCount,
            "knownPeers": peerPeripheralIds.count,
            "queuedChunks": queuedCount,
            "txFrames": txFrames,
            "txChunks": txChunks,
            "rxFrames": rxFrames,
            "rxChunks": rxChunks,
            "droppedFrames": droppedFrames,
            "relayedFrames": relayedFrames,
            "lastError": lastError ?? NSNull(),
            "peers": peerPayloads,
            "updatedAt": Int(Date().timeIntervalSince1970 * 1000)
        ]
    }

    private func managerState(_ state: CBManagerState?) -> String {
        guard let state else { return "unknown" }
        switch state {
        case .unknown:
            return "unknown"
        case .resetting:
            return "resetting"
        case .unsupported:
            return "unsupported"
        case .unauthorized:
            return "unauthorized"
        case .poweredOff:
            return "off"
        case .poweredOn:
            return "on"
        @unknown default:
            return "unknown"
        }
    }

    private func bluetoothState() -> String {
        let central = managerState(centralManager?.state)
        let peripheral = managerState(peripheralManager?.state)
        if central == "on" && peripheral == "on" { return "on" }
        if central == "unsupported" || peripheral == "unsupported" { return "unsupported" }
        if central == "unauthorized" || peripheral == "unauthorized" { return "unauthorized" }
        if central == "off" || peripheral == "off" { return "off" }
        return "\(central)/\(peripheral)"
    }

    private func permissionState() -> String {
        switch CBManager.authorization {
        case .allowedAlways:
            return "granted"
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        case .notDetermined:
            return "not-determined"
        @unknown default:
            return "unknown"
        }
    }

    private func emitStatus() {
        notifyListeners(eventStatus, data: statusPayload())
    }

    private func rememberError(_ message: String) {
        lastError = message
        emitStatus()
    }

    private func dropInboundFrame() {
        droppedFrames += 1
        emitStatus()
    }

    private func tryStartRadio() {
        guard let call = pendingStartCall else { return }
        guard let central = centralManager, let peripheral = peripheralManager else { return }

        if let unavailable = unavailableReason(central.state) ?? unavailableReason(peripheral.state) {
            pendingStartCall = nil
            lastError = unavailable
            stopRadio()
            call.unavailable(unavailable)
            return
        }

        guard central.state == .poweredOn, peripheral.state == .poweredOn else { return }

        running = true
        startPeripheralRole()
        startCentralRole()
        pendingStartCall = nil
        call.resolve()
        emitStatus()
    }

    private func unavailableReason(_ state: CBManagerState) -> String? {
        switch state {
        case .unsupported:
            return "Bluetooth LE is not supported on this device"
        case .unauthorized:
            return "Bluetooth permission is denied"
        case .poweredOff:
            return "Bluetooth is off"
        default:
            return nil
        }
    }

    private func startPeripheralRole() {
        guard let manager = peripheralManager, let serviceUUID else { return }

        manager.removeAllServices()
        let characteristic = CBMutableCharacteristic(
            type: frameCharacteristicUUID,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        let service = CBMutableService(type: serviceUUID, primary: true)
        let wideCharacteristic = CBMutableCharacteristic(
            type: wideFrameCharacteristicUUID,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        service.characteristics = [characteristic, wideCharacteristic]
        frameCharacteristic = characteristic
        manager.add(service)
        emitStatus()
    }

    private func startAdvertising() {
        guard let manager = peripheralManager, let serviceUUID, running, manager.state == .poweredOn else { return }
        if manager.isAdvertising {
            manager.stopAdvertising()
        }
        advertisingActive = false
        manager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceUUID]
        ])
        emitStatus()
    }

    private func startCentralRole() {
        guard let central = centralManager, let serviceUUID, running, central.state == .poweredOn else { return }
        central.stopScan()
        // OR semantics: CoreBluetooth surfaces a peripheral advertising ANY of these,
        // so a member a window or two away (clock skew / a rotation boundary) is still
        // discovered. Falls back to serviceUUID alone when no wider set was supplied.
        let filter = scanUUIDs.isEmpty ? [serviceUUID] : scanUUIDs
        central.scanForPeripherals(
            withServices: filter,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        scanningActive = true
        emitStatus()
    }

    private func stopRadio() {
        stopKeepalive()
        keepaliveData = nil
        running = false
        advertisingActive = false
        scanningActive = false
        pendingStartCall = nil

        centralManager?.stopScan()
        for peripheral in peripherals.values {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        peripheralManager?.stopAdvertising()
        peripheralManager?.removeAllServices()

        centralManager = nil
        peripheralManager = nil
        frameCharacteristic = nil
        serviceUUID = nil
        scanUUIDs.removeAll()
        room = nil
        selfId = nil

        peripherals.removeAll()
        writableCharacteristics.removeAll()
        writeQueues.removeAll()
        writingPeripherals.removeAll()
        inbound.removeAll()
        forgetAllPeers()
        seenIds.removeAll()
        seenIdSet.removeAll()
        emitStatus()
    }

    private func sendFrame(_ call: CAPPluginCall, target: String) {
        guard running else {
            rememberError("native BLE transport is not running")
            call.unavailable("native BLE transport is not running")
            return
        }
        let data = call.getString("data", "")
        guard !data.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty else {
            rememberError("BLE frame data is required")
            call.unavailable("data is required")
            return
        }
        guard let envelope = buildEnvelope(target: target, data: data) else {
            rememberError("could not encode BLE envelope")
            call.unavailable("could not encode BLE envelope")
            return
        }
        guard envelope.count <= maxEnvelopeBytes else {
            rememberError("BLE frame is too large")
            call.unavailable("BLE frame is too large")
            return
        }

        let queued = writeEnvelope(target: target, envelope: envelope)
        txFrames += 1
        call.resolve(["queuedPeers": queued])
        emitStatus()
    }

    private func buildEnvelope(target: String, data: String) -> Data? {
        guard let room, let selfId else { return nil }
        // "h" = multi-hop TTL (hops remaining); see the Android plugin doc. A
        // receiver re-floods with h-1 while h > 0, so a frame reaches up to
        // initialHops links away; the message-id dedup keeps it loop-safe.
        let envelope: [String: Any] = [
            "v": 1,
            "r": room,
            "t": target,
            "f": selfId,
            "id": UUID().uuidString,
            "h": initialHops,
            "d": data
        ]
        return try? JSONSerialization.data(withJSONObject: envelope, options: [])
    }

    private func writeEnvelope(target: String, envelope: Data) -> Int {
        targetPeripherals(target).filter { enqueue(envelope, for: $0) }.count
    }

    /// Re-flood a received envelope to every writable peripheral EXCEPT the source.
    private func floodEnvelope(_ envelope: Data, exceptSource source: String) {
        let exceptId = UUID(uuidString: source)
        for peripheral in Array(peripherals.values) where peripheral.identifier != exceptId {
            _ = enqueue(envelope, for: peripheral)
        }
    }

    private func targetPeripherals(_ target: String) -> [CBPeripheral] {
        if target != broadcastPeer,
           let peripheralId = peerPeripheralIds[target],
           let peripheral = peripherals[peripheralId],
           writableCharacteristics[peripheralId] != nil {
            return [peripheral]
        }
        return Array(peripherals.values).filter { writableCharacteristics[$0.identifier] != nil }
    }

    private func enqueue(_ envelope: Data, for peripheral: CBPeripheral) -> Bool {
        let id = peripheral.identifier
        guard let characteristic = writableCharacteristics[id] else { return false }
        // This limit fits a single ATT request, including on peers that reject prepared writes.
        let maximumWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
        let chunks = MeshBleWire.fragment(
            envelope,
            messageId: UInt32.random(in: UInt32.min...UInt32.max),
            maximumWrite: maximumWrite,
            allowWide: characteristic.uuid == wideFrameCharacteristicUUID
        )
        guard let first = chunks.first else { return false }
        let wide = first[first.startIndex + 1] == 2
        let queue = writeQueues[id] ?? WriteQueue()
        guard queue.append(chunks, wide: wide) else {
            droppedFrames += 1
            rememberError("BLE peer transmit queue full")
            return false
        }
        writeQueues[id] = queue
        txChunks += chunks.count
        flush(peripheral)
        emitStatus()
        return true
    }

    private func flush(_ peripheral: CBPeripheral) {
        let id = peripheral.identifier
        guard running, !writingPeripherals.contains(id),
              let characteristic = writableCharacteristics[id],
              let next = writeQueues[id]?.poll() else {
            return
        }

        writingPeripherals.insert(id)
        peripheral.writeValue(next, for: characteristic, type: .withResponse)
    }

    private func handleChunk(source: String, data: Data, allowWide: Bool) {
        guard let chunk = MeshBleWire.parse(data, allowWide: allowWide), chunk.total <= maxEnvelopeBytes else {
            dropInboundFrame()
            return
        }
        rxChunks += 1

        let now = ProcessInfo.processInfo.systemUptime
        inbound = inbound.filter { $0.value.expiresAt > now }

        let key = "\(source):\(chunk.messageId)"
        let partial: Reassembly
        if let existing = inbound[key] {
            partial = existing
        } else {
            guard inbound.count < maxPendingEnvelopes else {
                dropInboundFrame()
                return
            }
            partial = Reassembly(chunk: chunk, now: now, ttl: reassemblyTtl)
            inbound[key] = partial
        }
        guard partial.total == chunk.total, partial.wide == chunk.wide else {
            inbound.removeValue(forKey: key)
            dropInboundFrame()
            return
        }
        if partial.chunks[chunk.index] != nil { return }
        guard chunk.payload.count <= maxEnvelopeBytes - partial.bytes else {
            inbound.removeValue(forKey: key)
            dropInboundFrame()
            return
        }

        partial.chunks[chunk.index] = chunk.payload
        partial.bytes += chunk.payload.count
        if chunk.wide { partial.expiresAt = min(now + reassemblyTtl, partial.startedAt + wideReassemblyLimit) }
        if partial.chunks.count == partial.total {
            inbound.removeValue(forKey: key)
            if let envelope = partial.join() {
                handleEnvelope(source: source, data: envelope)
            } else {
                dropInboundFrame()
            }
        } else if !chunk.wide {
            emitStatus()
        }
    }

    private func handleEnvelope(source: String, data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              var envelope = object as? [String: Any],
              number(envelope["v"]) == 1,
              let envelopeRoom = envelope["r"] as? String,
              let from = envelope["f"] as? String,
              let target = envelope["t"] as? String,
              let id = envelope["id"] as? String,
              let frameData = envelope["d"] as? String,
              let room,
              let selfId else {
            dropInboundFrame()
            return
        }

        guard envelopeRoom == room else {
            dropInboundFrame()
            return
        }
        guard !from.isEmpty, from != selfId else {
            dropInboundFrame()
            return
        }
        guard !target.isEmpty, !id.isEmpty, !frameData.isEmpty else {
            dropInboundFrame()
            return
        }
        // Dedup ONCE per id — gates delivery AND re-flood, so a frame circulating
        // the mesh is handled at most once per node.
        guard rememberSeen(id) else {
            dropInboundFrame()
            return
        }

        if let peripheralId = UUID(uuidString: source), writableCharacteristics[peripheralId] != nil {
            learnPeer(from, at: peripheralId)
        }

        let forUs = target == broadcastPeer || target == selfId
        // Broadcasts flood onward; a directed frame for someone else floods on
        // toward its target; a directed frame for us stops here.
        let relay = target == broadcastPeer || target != selfId
        let hops = number(envelope["h"]) ?? 0
        if initialHops > 0, relay, hops > 0 {
            envelope["h"] = hops - 1
            if let onward = try? JSONSerialization.data(withJSONObject: envelope, options: []),
               onward.count <= maxEnvelopeBytes {
                floodEnvelope(onward, exceptSource: source)
                relayedFrames += 1
            }
        }

        guard forUs else {
            emitStatus()
            return
        }

        rxFrames += 1
        notifyListeners(eventFrame, data: [
            "from": from,
            "data": frameData
        ])
        emitStatus()
    }

    private func number(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }

    private func bounded(_ value: Int, minimum: Int, maximum: Int) -> Int {
        return max(minimum, min(maximum, value))
    }

    /// Build the scanner's filter set from the optional `scanUuids` argument. Invalid
    /// entries are skipped rather than failing the start; serviceUUID is always the
    /// first entry, so a product that omits scanUuids keeps the classic single-UUID
    /// scan unchanged.
    private func parseScanUUIDs(_ call: CAPPluginCall, self selfUUID: CBUUID) -> [CBUUID] {
        var result: [CBUUID] = [selfUUID]
        guard let raw = call.getArray("scanUuids") else { return result }
        for entry in raw {
            guard let text = entry as? String else { continue }
            let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            guard UUID(uuidString: trimmed) != nil else { continue }
            let uuid = CBUUID(string: trimmed)
            if !result.contains(uuid) { result.append(uuid) }
        }
        return result
    }

    private func rememberSeen(_ id: String) -> Bool {
        if seenIdSet.contains(id) { return false }
        seenIdSet.insert(id)
        seenIds.append(id)
        while seenIds.count > maxSeenIds {
            let removed = seenIds.removeFirst()
            seenIdSet.remove(removed)
        }
        return true
    }

    private func learnPeer(_ peer: String, at peripheralId: UUID) {
        let previous = peerPeripheralIds.updateValue(peripheralId, forKey: peer)
        if previous != peripheralId {
            notifyListeners(eventPeer, data: ["peer": peer, "connected": true])
        }
    }

    private func forgetPeers(at peripheralId: UUID) {
        let peers = peerPeripheralIds.filter { $0.value == peripheralId }.map(\.key)
        for peer in peers {
            guard peerPeripheralIds[peer] == peripheralId else { continue }
            peerPeripheralIds.removeValue(forKey: peer)
            notifyListeners(eventPeer, data: ["peer": peer, "connected": false])
        }
    }

    private func forgetAllPeers() {
        let peers = Array(peerPeripheralIds.keys)
        peerPeripheralIds.removeAll()
        for peer in peers {
            notifyListeners(eventPeer, data: ["peer": peer, "connected": false])
        }
    }

    private func dropPeripheral(_ peripheral: CBPeripheral) {
        // Cancel the underlying GATT connection, not just our bookkeeping. Several
        // callers (service/characteristic-discovery errors, a failed write) drop a
        // peripheral whose CoreBluetooth link is still OPEN; without this it leaks a
        // scarce iOS connection slot forever and survives even stop() (which only
        // iterates the current `peripherals` dict). A no-op for an already
        // failed/disconnected peripheral, so it is safe on every teardown path —
        // mirrors Android's closeLink() → gatt.disconnect()/close().
        centralManager?.cancelPeripheralConnection(peripheral)
        let id = peripheral.identifier
        peripherals.removeValue(forKey: id)
        writableCharacteristics.removeValue(forKey: id)
        writeQueues.removeValue(forKey: id)
        writingPeripherals.remove(id)
        forgetPeers(at: id)
        emitStatus()
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        tryStartRadio()
        emitStatus()
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard running, peripherals[peripheral.identifier] == nil else { return }
        peripherals[peripheral.identifier] = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        emitStatus()
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard running, serviceUUID != nil else { return }
        peripheral.delegate = self
        // Discover the window UUID this peer actually serves under — one of our scan
        // set, not necessarily our own serviceUUID once rotation is in play.
        peripheral.discoverServices(scanUUIDs.isEmpty ? (serviceUUID.map { [$0] }) : scanUUIDs)
        emitStatus()
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if let error {
            rememberError("BLE connection failed: \(error.localizedDescription)")
        }
        dropPeripheral(peripheral)
        startCentralRole()
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if let error {
            lastError = "BLE peer disconnected: \(error.localizedDescription)"
        }
        dropPeripheral(peripheral)
        startCentralRole()
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard running, error == nil else {
            if let error {
                rememberError("BLE service discovery failed: \(error.localizedDescription)")
            }
            dropPeripheral(peripheral)
            return
        }
        guard let services = peripheral.services else { return }
        // The peer serves under whichever window UUID it currently advertises — one of
        // our scan set. We only asked CoreBluetooth for services in that set, so every
        // returned service is a mesh candidate; probe each for our frame characteristic.
        for service in services where scanUUIDs.isEmpty || scanUUIDs.contains(service.uuid) {
            peripheral.discoverCharacteristics([frameCharacteristicUUID, wideFrameCharacteristicUUID], for: service)
            emitStatus()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard running, error == nil, let characteristics = service.characteristics else {
            if let error {
                rememberError("BLE characteristic discovery failed: \(error.localizedDescription)")
            }
            dropPeripheral(peripheral)
            return
        }
        if let characteristic = characteristics.first(where: { $0.uuid == wideFrameCharacteristicUUID })
            ?? characteristics.first(where: { $0.uuid == frameCharacteristicUUID }) {
            writableCharacteristics[peripheral.identifier] = characteristic
            flush(peripheral)
            emitStatus()
            return
        }
        rememberError("BLE peer did not expose the mesh frame characteristic")
        dropPeripheral(peripheral)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writingPeripherals.remove(peripheral.identifier)
        guard error == nil else {
            if let error {
                rememberError("BLE characteristic write failed: \(error.localizedDescription)")
            }
            dropPeripheral(peripheral)
            return
        }
        flush(peripheral)
        emitStatus()
    }

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        tryStartRadio()
        emitStatus()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard running, error == nil else {
            if let error {
                rememberError("BLE service registration failed: \(error.localizedDescription)")
            }
            return
        }
        startAdvertising()
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            advertisingActive = false
            rememberError("BLE advertising failed: \(error.localizedDescription)")
        } else {
            advertisingActive = true
            emitStatus()
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        var result = CBATTError.success
        for request in requests {
            let wide = request.characteristic.uuid == wideFrameCharacteristicUUID
            guard wide || request.characteristic.uuid == frameCharacteristicUUID,
                  request.offset == 0, let value = request.value else {
                result = .requestNotSupported
                dropInboundFrame()
                continue
            }
            handleChunk(source: request.central.identifier.uuidString, data: value, allowWide: wide)
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: result)
        }
    }

    private final class WriteQueue {
        private var chunks: [Data] = []
        private var first = 0
        private var bytes = 0

        var count: Int { chunks.count - first }

        func append(_ batch: [Data], wide: Bool) -> Bool {
            let maxChunks = wide ? MeshBleWire.maxWideChunks : 512
            let maxBytes = wide ? MeshBleWire.maxEnvelopeBytes + MeshBleWire.maxWideChunks * MeshBleWire.wideHeader : 128 * 1024
            let addedBytes = batch.reduce(0) { $0 + $1.count }
            guard batch.count <= maxChunks - count, addedBytes <= maxBytes - bytes else { return false }
            chunks.append(contentsOf: batch)
            bytes += addedBytes
            return true
        }

        func poll() -> Data? {
            guard count > 0 else { return nil }
            let next = chunks[first]
            chunks[first] = Data()
            bytes -= next.count
            first += 1
            if count == 0 {
                chunks.removeAll(keepingCapacity: true)
                first = 0
            } else if first >= 512, first >= count {
                chunks.removeFirst(first)
                first = 0
            }
            return next
        }
    }

    private final class Reassembly {
        let total: Int
        let wide: Bool
        let startedAt: TimeInterval
        var expiresAt: TimeInterval
        var chunks: [Int: Data] = [:]
        var bytes = 0

        init(chunk: MeshBleWire.Chunk, now: TimeInterval, ttl: TimeInterval) {
            total = chunk.total
            wide = chunk.wide
            startedAt = now
            expiresAt = now + ttl
        }

        func join() -> Data? {
            var joined = Data()
            for index in 0..<total {
                guard let chunk = chunks[index] else { return nil }
                joined.append(chunk)
            }
            return joined
        }
    }
}
