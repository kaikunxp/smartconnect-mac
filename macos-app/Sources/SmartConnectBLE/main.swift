import Foundation
import CoreBluetooth
import CryptoKit

// smartconnect-ble wake --real-id <base64> --frame <base64>
// Native macOS CoreBluetooth Central helper that scans for a paired Motorola phone's
// 0x5246 service-data advert, verifies its salted nonce, connects, subscribes to 0x0722/0x0726,
// and writes the sealed Wi-Fi invite frame to characteristic 0x0722 so the phone wakes in the background.

let svcReadyFor = CBUUID(string: "5246")
let chrInvite = CBUUID(string: "0722")
let chrNotify = CBUUID(string: "0726")

func isNonceOf(_ nonce: Data, realIdB64: String) -> Bool {
    guard nonce.count == 16 else { return false }
    let real = Data(base64Encoded: realIdB64) ?? Data(realIdB64.utf8)
    let salt = nonce.prefix(8)
    var hasher = SHA256()
    hasher.update(data: real)
    hasher.update(data: salt)
    let digest = Data(hasher.finalize())
    return digest.prefix(8) == nonce.suffix(8)
}

final class BleWaker: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let realId: String
    private let frame: Data
    private var central: CBCentralManager!
    private var target: CBPeripheral?
    private var inviteChr: CBCharacteristic?
    private var finished = false

    init(realId: String, frame: Data) {
        self.realId = realId
        self.frame = frame
        super.init()
        self.central = CBCentralManager(delegate: self, queue: .main)
    }

    private func finish(exitCode: Int32, message: String) {
        guard !finished else { return }
        finished = true
        if let t = target {
            central.cancelPeripheralConnection(t)
        }
        central.stopScan()
        if exitCode == 0 {
            print(message)
        } else {
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
        exit(exitCode)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
                self?.finish(exitCode: 1, message: "phone not found over Bluetooth LE (is Bluetooth on on the phone?)")
            }
        case .poweredOff:
            finish(exitCode: 1, message: "Bluetooth is off on this Mac")
        case .unauthorized:
            finish(exitCode: 1, message: "Bluetooth permission denied for Smart Connect")
        case .unsupported:
            finish(exitCode: 1, message: "Bluetooth LE is unsupported on this Mac")
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard target == nil else { return }
        guard let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
              let payload = serviceData[svcReadyFor],
              payload.count >= 16 else { return }
        let nonce = Data(payload.suffix(16))
        guard isNonceOf(nonce, realIdB64: realId) else { return }

        target = peripheral
        peripheral.delegate = self
        central.stopScan()
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([svcReadyFor])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish(exitCode: 1, message: "failed to connect over BLE: \(error?.localizedDescription ?? "unknown error")")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            finish(exitCode: 1, message: "BLE service discovery failed: \(error.localizedDescription)")
            return
        }
        guard let svc = peripheral.services?.first(where: { $0.uuid == svcReadyFor }) else {
            finish(exitCode: 1, message: "phone has no 0x5246 GATT service")
            return
        }
        peripheral.discoverCharacteristics([chrInvite, chrNotify], for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            finish(exitCode: 1, message: "BLE characteristic discovery failed: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else {
            finish(exitCode: 1, message: "no GATT characteristics found")
            return
        }
        for c in chars {
            if c.uuid == chrInvite {
                inviteChr = c
                peripheral.setNotifyValue(true, for: c)
            } else if c.uuid == chrNotify {
                peripheral.setNotifyValue(true, for: c)
            }
        }
        guard let inv = inviteChr else {
            finish(exitCode: 1, message: "characteristic 0x0722 missing")
            return
        }
        // Small settle delay for CCCD subscriptions before writing the invite frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.finished else { return }
            peripheral.writeValue(self.frame, for: inv, type: .withResponse)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            finish(exitCode: 1, message: "writing BLE invite to 0x0722 failed: \(error.localizedDescription)")
            return
        }
        // Keep the link up briefly while the phone dials our Wi-Fi WebSocket.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.finish(exitCode: 0, message: "invite sent over Bluetooth; the phone should connect in a moment")
        }
    }
}

let args = CommandLine.arguments
func argValue(_ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

guard args.count >= 2, args[1] == "wake",
      let realId = argValue("--real-id"),
      let frameB64 = argValue("--frame"),
      let frameData = Data(base64Encoded: frameB64) else {
    FileHandle.standardError.write(Data("usage: smartconnect-ble wake --real-id <b64> --frame <b64>\n".utf8))
    exit(2)
}

let waker = BleWaker(realId: realId, frame: frameData)
withExtendedLifetime(waker) {
    RunLoop.main.run()
}
