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
public extension CBPeripheralDelegate {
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
  func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?)
  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?)
}
public extension CBCentralManagerDelegate {
  func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData a: [String: Any], rssi: NSNumber) {}
  func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {}
  func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {}
  func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {}
}

/// Fake peripherals in range. Supports delayed disconnect, concurrent-connect overlap tracking, and manual ad injection.
public final class CBPeripheral {
  public static var only: CBPeripheral! {
    didSet {
      if let only { all = [only] } else { all = [] }
    }
  }
  public static var all: [CBPeripheral] = []
  public let identifier = UUID(), name: String?, services: [CBService]?
  public var advertisement: [String: Any]
  public weak var delegate: CBPeripheralDelegate?
  public fileprivate(set) var state = CBPeripheralState.disconnected
  public private(set) var connects = 0
  public private(set) var cancels = 0
  public private(set) var activeConnects = 0
  public private(set) var maxConcurrentConnects = 0
  public var disconnectDelay: TimeInterval = 0
  public var connectDelay: TimeInterval = 0
  public var allowLateConnect = false
  public var neverDisconnect = false
  public var failNextConnect = false
  public var onConnect: () -> Void = {}
  public var onDiscoverCharacteristics: (CBPeripheral, CBService) -> Void = { _, _ in }
  public var onRead: (CBPeripheral, CBCharacteristic) -> Void = { _, _ in }
  public var onWrite: (CBPeripheral, CBCharacteristic, Data) -> Void = { _, _, _ in }
  public var onCancel: () -> Void = {}
  fileprivate weak var central: CBCentralManager?
  private var connectionGen = 0
  private let lock = NSLock()
  public init(_ n: String, _ adv: [String: Any], _ s: [CBService]) { name = n; advertisement = adv; services = s }

  fileprivate func markConnecting(_ c: CBCentralManager) -> Int {
    central = c
    return lock.withLock {
      connectionGen += 1
      state = .connecting
      return connectionGen
    }
  }

  fileprivate func connect(_ c: CBCentralManager, expectedGen: Int? = nil) {
    central = c
    let (proceed, shouldFail): (Bool, Bool) = lock.withLock {
      if let expectedGen, expectedGen != connectionGen && !allowLateConnect { return (false, false) }
      if failNextConnect {
        failNextConnect = false
        state = .disconnected
        return (false, true)
      }
      if expectedGen == nil { connectionGen += 1 }
      activeConnects += 1
      if activeConnects > maxConcurrentConnects { maxConcurrentConnects = activeConnects }
      state = .connected
      connects += 1
      return (true, false)
    }
    if shouldFail {
      c.delegate?.centralManager(c, didFailToConnect: self, error: nil)
      return
    }
    guard proceed else { return }
    onConnect()
    c.delegate?.centralManager(c, didConnect: self)
  }

  public func drop() {
    let prev: CBCentralManager? = lock.withLock {
      guard state != .disconnected, let c = central else { return nil }
      state = .disconnected
      if activeConnects > 0 { activeConnects -= 1 }
      return c
    }
    prev?.delegate?.centralManager(prev!, didDisconnectPeripheral: self, error: nil)
  }

  fileprivate func cancel(_ c: CBCentralManager) {
    let (gen, delay, stall): (Int, TimeInterval, Bool) = lock.withLock {
      cancels += 1
      return (connectionGen, disconnectDelay, neverDisconnect)
    }
    onCancel()
    if stall {
      lock.withLock { if state == .connected || state == .connecting { state = .disconnecting } }
      return
    }
    if delay > 0 {
      lock.withLock { if state == .connected || state == .connecting { state = .disconnecting } }
      c.queue.asyncAfter(deadline: .now() + delay) {
        let sameGen: Bool = self.lock.withLock { self.connectionGen == gen }
        if sameGen {
          self.drop()
        } else {
          // Deliver stale didDisconnectPeripheral strictly to the prior round's central (which has delegate == nil).
          c.delegate?.centralManager(c, didDisconnectPeripheral: self, error: nil)
        }
      }
    } else {
      drop()
    }
  }

  private func later(_ f: @escaping () -> Void) { central!.queue.async { if self.state == .connected { f() } } }
  public func discoverServices(_ u: [CBUUID]?) { later { self.delegate?.peripheral(self, didDiscoverServices: nil) } }
  public func discoverCharacteristics(_ u: [CBUUID]?, for s: CBService) {
    later {
      self.onDiscoverCharacteristics(self, s)
      self.delegate?.peripheral(self, didDiscoverCharacteristicsFor: s, error: nil)
    }
  }
  public func setNotifyValue(_ on: Bool, for c: CBCharacteristic) { later { c.isNotifying = on; self.delegate?.peripheral(self, didUpdateNotificationStateFor: c, error: nil) } }
  public func writeValue(_ d: Data, for c: CBCharacteristic, type: CBCharacteristicWriteType) { later { self.onWrite(self, c, d) } }
  public func readValue(for c: CBCharacteristic) { later { self.onRead(self, c) } }
  public func readRSSI() {}
  public func maximumWriteValueLength(for t: CBCharacteristicWriteType) -> Int { 20 }
}

public final class CBCentralManager {
  private static let lock = NSLock()
  public private(set) static var last: CBCentralManager?
  public weak var delegate: CBCentralManagerDelegate?
  public let state = CBManagerState.poweredOn
  fileprivate let queue: DispatchQueue
  public init(delegate d: CBCentralManagerDelegate?, queue q: DispatchQueue, options: [String: Any]? = nil) {
    delegate = d; queue = q
    Self.lock.withLock { Self.last = self }
    q.async { self.delegate?.centralManagerDidUpdateState(self) }
  }
  public func scanForPeripherals(withServices s: [CBUUID]?, options: [String: Any]? = nil) {
    queue.async {
      for p in CBPeripheral.all {
        self.delegate?.centralManager(self, didDiscover: p, advertisementData: p.advertisement, rssi: -50)
      }
    }
  }
  public func emitDiscover(_ p: CBPeripheral, advertisementData a: [String: Any]) {
    queue.sync {
      self.delegate?.centralManager(self, didDiscover: p, advertisementData: a, rssi: -50)
    }
  }
  public func emitConnect(_ p: CBPeripheral) {
    queue.sync {
      p.state = .connected
      self.delegate?.centralManager(self, didConnect: p)
    }
  }
  public func emitFailToConnect(_ p: CBPeripheral) {
    queue.sync {
      self.delegate?.centralManager(self, didFailToConnect: p, error: nil)
    }
  }
  public func emitDisconnect(_ p: CBPeripheral) {
    queue.sync {
      self.delegate?.centralManager(self, didDisconnectPeripheral: p, error: nil)
    }
  }
  public func stopScan() {}
  public func retrievePeripherals(withIdentifiers i: [UUID]) -> [CBPeripheral] { CBPeripheral.all.filter { i.contains($0.identifier) } }
  public func connect(_ p: CBPeripheral, options: [String: Any]? = nil) {
    if p.connectDelay > 0 {
      let gen = p.markConnecting(self)
      queue.asyncAfter(deadline: .now() + p.connectDelay) { p.connect(self, expectedGen: gen) }
    } else {
      queue.async { p.connect(self) }
    }
  }
  public func cancelPeripheralConnection(_ p: CBPeripheral) { queue.async { p.cancel(self) } }
}
