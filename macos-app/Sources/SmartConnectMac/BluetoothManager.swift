import Foundation
import CoreBluetooth
import IOBluetooth

/// Provides the Mac's Bluetooth MAC address for QR pairing and hosts the ReadyFor GATT service
/// (0x5246) via CoreBluetooth CBPeripheralManager.
final class BluetoothManager: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    @Published var localAddress: String?
    @Published var stateDescription: String = "Initializing"

    private var peripheralManager: CBPeripheralManager?
    private let serviceUUID = CBUUID(string: "5246")
    private let writeUUID = CBUUID(string: "0722")
    private let writeNRUUID = CBUUID(string: "0726")
    private let writeNotifyUUID = CBUUID(string: "0728")
    private let notifyUUID = CBUUID(string: "5247")
    private var serviceAdded = false

    override init() {
        super.init()
        if let raw = IOBluetoothHostController.default()?.addressAsString() {
            self.localAddress = raw.replacingOccurrences(of: "-", with: ":").uppercased()
        }
    }

    func startPeripheral() {
        guard peripheralManager == nil else { return }
        peripheralManager = CBPeripheralManager(delegate: self, queue: .global(qos: .utility))
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        DispatchQueue.main.async {
            switch peripheral.state {
            case .poweredOn:
                self.stateDescription = "Powered On"
                self.setupServiceIfNeeded(peripheral)
            case .poweredOff:
                self.stateDescription = "Powered Off"
            case .unauthorized:
                self.stateDescription = "Unauthorized"
            case .unsupported:
                self.stateDescription = "Unsupported"
            default:
                self.stateDescription = "Unavailable"
            }
        }
    }

    private func setupServiceIfNeeded(_ peripheral: CBPeripheralManager) {
        guard !serviceAdded else { return }
        serviceAdded = true
        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [
            CBMutableCharacteristic(type: writeUUID, properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable]),
            CBMutableCharacteristic(type: writeNRUUID, properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable]),
            CBMutableCharacteristic(type: writeNotifyUUID, properties: [.write, .writeWithoutResponse, .notify], value: nil, permissions: [.writeable]),
            CBMutableCharacteristic(type: notifyUUID, properties: [.notify], value: nil, permissions: [.readable])
        ]
        peripheral.add(service)
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
            CBAdvertisementDataLocalNameKey: Host.current().localizedName ?? "Mac"
        ])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for req in requests {
            peripheral.respond(to: req, withResult: .success)
        }
    }
}
