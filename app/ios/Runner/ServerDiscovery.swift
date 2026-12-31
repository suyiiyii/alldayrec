import Foundation

/// Resolve Bonjour records into numeric endpoints. Neither service names
/// nor TXT data can supply a URL, port, or a hostname to be resolved later.
final class ServerDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
  private let browser = NetServiceBrowser()
  private var services: [NetService] = []
  private var done: (([[String: Any]]) -> Void)?

  func start(_ completion: @escaping ([[String: Any]]) -> Void) {
    guard done == nil else { completion([]); return }
    done = completion
    browser.delegate = self
    browser.searchForServices(ofType: "_alldayrec._tcp.", inDomain: "local.")
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.finish() }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    services.append(service)
    service.delegate = self
    service.resolve(withTimeout: 4)
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
    services.removeAll { $0 == service }
  }

  private func finish() {
    browser.stop()
    var rows = [[String: Any]]()
    for service in services {
      defer { service.stop() }
      guard let data = service.txtRecordData() else { continue }
      let fields = NetService.dictionary(fromTXTRecord: data)
      func value(_ key: String) -> String {
        fields[key].flatMap { String(data: $0, encoding: .utf8) } ?? ""
      }
      for address in service.addresses ?? [] {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = address.withUnsafeBytes { raw -> Int32 in
          guard let base = raw.baseAddress else { return EAI_FAIL }
          return getnameinfo(base.assumingMemoryBound(to: sockaddr.self), socklen_t(raw.count),
                             &host, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST)
        }
        if status == 0 {
          rows.append(["host": String(cString: host), "port": service.port, "v": value("v"),
                       "server_id": value("server_id"), "name": value("name")])
        }
      }
    }
    services.removeAll()
    done?(rows)
    done = nil
  }
}
