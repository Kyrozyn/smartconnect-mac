@preconcurrency import CoreBluetooth
import Foundation

/// Wakes a paired phone whose Smart Connect app is backgrounded via Bluetooth LE.
///
/// Protocol (docs/protocol/pairing-and-discovery.md#bluetooth-le-wake):
/// 1. Scan WITHOUT a service UUID filter (in background `0x5246` appears only in service data).
/// 2. Match 20-byte `0x5246` service data whose trailing 16 bytes match `DeviceIdentity.isNonce`.
/// 3. Connect as GATT central, discover service `0x5246`, enable notifications/indications on
///    `0x0722` and `0x0726`, and write one sealed `cmd 1` invite frame to `0x0722`.
public actor BLEWakeService {
    private static let serviceUUIDString = "5246"
    private static let inviteCharUUIDString = "0722"
    private static let notifyCharUUIDString = "0726"

    private let identity: DeviceIdentity
    private var bridge: BLECentralBridge?

    public init(identity: DeviceIdentity) {
        self.identity = identity
    }

    public func wake(phone: PairedPhone, token: InviteToken, controlPort: UInt16,
                     includeADBProxy: Bool = false,
                     timeout: Duration = .seconds(30)) async throws(TransportError)
    {
        let policyAddrs = NetworkInterfaces.policyAddresses(includeADBProxy: includeADBProxy)
        guard !policyAddrs.isEmpty else {
            throw .connectionFailed("no active LAN or USB interface for BLE invite")
        }
        let inviteFrame: Data
        do {
            inviteFrame = try DiscoveryInvite(identity: identity, token: token, port: controlPort,
                                              policies: policyAddrs.policiesArray()).sealed(by: identity, key: phone.key)
        } catch {
            throw .sendFailed("BLE invite seal failed: \(error)")
        }

        let currentBridge: BLECentralBridge
        if let existing = bridge {
            currentBridge = existing
        } else {
            currentBridge = await MainActor.run {
                BLECentralBridge(serviceUUID: CBUUID(string: Self.serviceUUIDString),
                                 inviteCharUUID: CBUUID(string: Self.inviteCharUUIDString),
                                 notifyCharUUID: CBUUID(string: Self.notifyCharUUIDString))
            }
            bridge = currentBridge
        }

        try await currentBridge.wake(realDeviceId: phone.realDeviceId, inviteFrame: inviteFrame, timeout: timeout)
    }
}

// MARK: - MainActor CoreBluetooth Bridge

@MainActor
private final class BLECentralBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let serviceUUID: CBUUID
    private let inviteCharUUID: CBUUID
    private let notifyCharUUID: CBUUID

    private var central: CBCentralManager?
    private var activePeripheral: CBPeripheral?
    private var inviteCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    private var targetRealDeviceId: String?
    private var pendingInvite: Data?
    private var pendingContinuation: CheckedContinuation<Result<Void, TransportError>, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var enabledNotifyCount = 0
    private var expectedNotifyCount = 0
    private var writeStarted = false

    init(serviceUUID: CBUUID, inviteCharUUID: CBUUID, notifyCharUUID: CBUUID) {
        self.serviceUUID = serviceUUID
        self.inviteCharUUID = inviteCharUUID
        self.notifyCharUUID = notifyCharUUID
        super.init()
    }

    func wake(realDeviceId: String, inviteFrame: Data, timeout: Duration) async throws(TransportError) {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }

        cancelInFlight(with: .cancelled)

        let result: Result<Void, TransportError> = await withCheckedContinuation { continuation in
            targetRealDeviceId = realDeviceId
            pendingInvite = inviteFrame
            pendingContinuation = continuation
            enabledNotifyCount = 0
            expectedNotifyCount = 0
            writeStarted = false

            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.finish(with: .failure(.timedOut))
            }

            if central?.state == .poweredOn {
                startScanning()
            }
        }
        try result.get()
    }

    private func startScanning() {
        // Must pass `withServices: nil` — background adverts carry 0x5246 only in service data.
        central?.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func cancelInFlight(with error: TransportError) {
        if pendingContinuation != nil {
            finish(with: .failure(error))
        }
    }

    private func finish(with result: Result<Void, TransportError>) {
        timeoutTask?.cancel()
        timeoutTask = nil
        central?.stopScan()
        if let peripheral = activePeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        inviteCharacteristic = nil
        notifyCharacteristic = nil
        targetRealDeviceId = nil
        pendingInvite = nil
        let cont = pendingContinuation
        pendingContinuation = nil
        cont?.resume(returning: result)
    }

    // MARK: CBCentralManagerDelegate

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            guard self.pendingContinuation != nil else { return }
            switch central.state {
            case .poweredOn:
                self.startScanning()
            case .poweredOff, .unauthorized, .unsupported:
                self.finish(with: .failure(.connectionFailed("Bluetooth unavailable (\(central.state.rawValue))")))
            default:
                break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber)
    {
        // Extract 20-byte service data for 0x5246 (bytes 4..<20 are the phone's nonce id)
        // before hopping into MainActor isolation since advertisementData is non-Sendable.
        guard let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
              let payload = serviceData[CBUUID(string: "5246")],
              payload.count >= 20
        else { return }
        let nonce = Data(payload.suffix(16))

        MainActor.assumeIsolated {
            guard let targetId = self.targetRealDeviceId,
                  self.activePeripheral == nil,
                  DeviceIdentity.isNonce(nonce, of: targetId)
            else { return }

            central.stopScan()
            self.activePeripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard peripheral.identifier == self.activePeripheral?.identifier else { return }
            peripheral.discoverServices([self.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        let message = error.map { "\($0)" } ?? "unknown error"
        MainActor.assumeIsolated {
            guard peripheral.identifier == self.activePeripheral?.identifier else { return }
            self.finish(with: .failure(.connectionFailed("BLE connect failed: \(message)")))
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        MainActor.assumeIsolated {
            if self.writeStarted {
                // Phone sometimes drops the LE link right after dialing the control channel.
                self.finish(with: .success(()))
            } else if peripheral.identifier == self.activePeripheral?.identifier {
                self.finish(with: .failure(.closed))
            }
        }
    }

    // MARK: CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        let errText = error.map { "\($0)" }
        MainActor.assumeIsolated {
            if let errText {
                self.finish(with: .failure(.connectionFailed("BLE service discovery: \(errText)")))
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == self.serviceUUID }) else {
                self.finish(with: .failure(.connectionFailed("BLE service 0x5246 missing")))
                return
            }
            peripheral.discoverCharacteristics([self.inviteCharUUID, self.notifyCharUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: (any Error)?)
    {
        let errText = error.map { "\($0)" }
        MainActor.assumeIsolated {
            if let errText {
                self.finish(with: .failure(.connectionFailed("BLE char discovery: \(errText)")))
                return
            }
            guard let chars = service.characteristics else { return }
            for char in chars {
                if char.uuid == self.inviteCharUUID { self.inviteCharacteristic = char }
                if char.uuid == self.notifyCharUUID { self.notifyCharacteristic = char }
            }
            guard let inviteChar = self.inviteCharacteristic else {
                self.finish(with: .failure(.connectionFailed("BLE characteristic 0x0722 missing")))
                return
            }
            // Enable indications on 0x0722 and notifications on 0x0726 before writing.
            self.enabledNotifyCount = 0
            var targets: [CBCharacteristic] = [inviteChar]
            if let notifyChar = self.notifyCharacteristic { targets.append(notifyChar) }
            self.expectedNotifyCount = targets.count
            for ch in targets {
                peripheral.setNotifyValue(true, for: ch)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: (any Error)?)
    {
        MainActor.assumeIsolated {
            self.enabledNotifyCount += 1
            guard self.enabledNotifyCount >= self.expectedNotifyCount,
                  !self.writeStarted,
                  let inviteChar = self.inviteCharacteristic,
                  let frame = self.pendingInvite
            else { return }
            self.writeStarted = true
            peripheral.writeValue(frame, for: inviteChar, type: .withResponse)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: (any Error)?)
    {
        let errText = error.map { "\($0)" }
        MainActor.assumeIsolated {
            if let errText {
                self.finish(with: .failure(.sendFailed("BLE write failed: \(errText)")))
            } else {
                // Give the phone a brief window to dial over Wi-Fi, then finish cleanly.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    self?.finish(with: .success(()))
                }
            }
        }
    }
}

private extension TransportError {
    static let cancelled: TransportError = .connectionFailed("superseded by newer BLE wake")
}
