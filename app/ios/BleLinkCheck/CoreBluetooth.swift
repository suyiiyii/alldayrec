// A radio in memory under CoreBluetooth's name, with the part of its API that Ble.swift calls: no device, no permission.
@_exported import Foundation

public struct CBUUID: Hashable {
  let s: String
  public init(string: String) { s = string.uppercased() }
}
public struct CBCharacteristicProperties: OptionSet {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }
  public static let read = Self(rawValue: 2), write = Self(rawValue: 8), notify = Self(rawValue: 16), indicate = Self(rawValue: 32)
}
public enum CBCharacteristicWriteType { case withResponse, withoutResponse }
public enum CBManagerState: Int { case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn }
public enum CBPeripheralState { case disconnected, connecting, connected, disconnecting }
public struct CBError: Error {
  public enum Code { case peerRemovedPairingInformation }
  public let code: Code
  public init(_ c: Code) { code = c }
}
public struct CBATTError: Error { public enum Code { case insufficientAuthentication, insufficientEncryption }; public let code: Code }
public let CBAdvertisementDataLocalNameKey = "name", CBAdvertisementDataManufacturerDataKey = "mfr", CBAdvertisementDataIsConnectable = "connectable"
public let CBAdvertisementDataServiceUUIDsKey = "services", CBCentralManagerScanOptionAllowDuplicatesKey = "duplicates"
public let CBCentralManagerOptionRestoreIdentifierKey = "restore", CBCentralManagerRestoredStatePeripheralsKey = "restored"

public final class CBCharacteristic {
  public let uuid: CBUUID, properties: CBCharacteristicProperties
  public var value: Data?, isNotifying = false
  public init(_ u: CBUUID, _ p: CBCharacteristicProperties) { uuid = u; properties = p }
}
public final class CBService {
  public let uuid: CBUUID
  public var characteristics: [CBCharacteristic]?
  public init(_ u: CBUUID, _ c: [CBCharacteristic]) { uuid = u; characteristics = c }
}

public protocol CBPeripheralDelegate: AnyObject {
  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?)
  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?)
  func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?)
  func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?)
  func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?)
}
public extension CBPeripheralDelegate {  // Nearby connects to nothing
  func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {}
  func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {}
  func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {}
  func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {}
  func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {}
}
public protocol CBCentralManagerDelegate: AnyObject {
  func centralManagerDidUpdateState(_ c: CBCentralManager)
  func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData a: [String: Any], rssi: NSNumber)
  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral)
  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?)
}
public extension CBCentralManagerDelegate {
  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {}
  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {}
}

/// The one recorder in range. `onWrite` is its firmware: it answers on the queue the phone's callbacks come on.
public final class CBPeripheral {
  public static var only: CBPeripheral!
  public let identifier = UUID(), name: String?, services: [CBService]?
  public let advertisement: [String: Any]
  public weak var delegate: CBPeripheralDelegate?
  public fileprivate(set) var state = CBPeripheralState.disconnected
  public private(set) var connects = 0
  public var onConnect: () -> Void = {}
  public var onRead: (CBPeripheral, CBCharacteristic) -> Void = { _, _ in }
  public var onWrite: (CBPeripheral, CBCharacteristic, Data) -> Void = { _, _, _ in }
  fileprivate weak var central: CBCentralManager?
  public init(_ n: String, _ adv: [String: Any], _ s: [CBService]) { name = n; advertisement = adv; services = s }

  fileprivate func connect(_ c: CBCentralManager) { central = c; state = .connected; connects += 1; onConnect(); c.delegate?.centralManager(c, didConnect: self) }
  public func drop() {
    guard state == .connected, let c = central else { return }
    state = .disconnected
    c.delegate?.centralManager(c, didDisconnectPeripheral: self, error: nil)
  }
  private func later(_ f: @escaping () -> Void) { central!.queue.async { if self.state == .connected { f() } } }
  public func discoverServices(_ u: [CBUUID]?) { later { self.delegate?.peripheral(self, didDiscoverServices: nil) } }
  public func discoverCharacteristics(_ u: [CBUUID]?, for s: CBService) { later { self.delegate?.peripheral(self, didDiscoverCharacteristicsFor: s, error: nil) } }
  public func setNotifyValue(_ on: Bool, for c: CBCharacteristic) { later { c.isNotifying = on; self.delegate?.peripheral(self, didUpdateNotificationStateFor: c, error: nil) } }
  public func writeValue(_ d: Data, for c: CBCharacteristic, type: CBCharacteristicWriteType) { later { self.onWrite(self, c, d) } }
  public func readValue(for c: CBCharacteristic) { later { self.onRead(self, c) } }
  public func readRSSI() {}
  public func maximumWriteValueLength(for t: CBCharacteristicWriteType) -> Int { 20 }
}
public final class CBCentralManager {
  public weak var delegate: CBCentralManagerDelegate?
  public let state = CBManagerState.poweredOn
  fileprivate let queue: DispatchQueue
  public init(delegate d: CBCentralManagerDelegate?, queue q: DispatchQueue, options: [String: Any]? = nil) {
    delegate = d; queue = q
    q.async { self.delegate?.centralManagerDidUpdateState(self) }
  }
  public func scanForPeripherals(withServices s: [CBUUID]?, options: [String: Any]? = nil) {
    queue.async { let p = CBPeripheral.only!; self.delegate?.centralManager(self, didDiscover: p, advertisementData: p.advertisement, rssi: -50) }
  }
  public func stopScan() {}
  public func retrievePeripherals(withIdentifiers i: [UUID]) -> [CBPeripheral] { [CBPeripheral.only].filter { i.contains($0!.identifier) }.map { $0! } }
  public func connect(_ p: CBPeripheral, options: [String: Any]? = nil) { queue.async { p.connect(self) } }
  public func cancelPeripheralConnection(_ p: CBPeripheral) { queue.async { p.drop() } }
}
