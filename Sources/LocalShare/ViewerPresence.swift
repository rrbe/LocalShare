import Foundation
import Darwin

// 全部读写由 FileServer 的会话锁保护。反查在锁外串行执行。
struct ViewerPresence {
    private struct Visitor {
        let since: Date
        var lastSeen: Date
        var name: String?
        var lookingUp = false
    }

    private var visitors: [String: Visitor] = [:]
    private static let window: TimeInterval = 45

    mutating func touch(_ ip: String, lookupName: Bool) -> Bool {
        let now = Date()
        var visitor = visitors[ip] ?? Visitor(since: now, lastSeen: now)
        visitor.lastSeen = now
        let needsLookup = lookupName && visitor.name == nil && !visitor.lookingUp
        if needsLookup { visitor.lookingUp = true }
        visitors[ip] = visitor
        return needsLookup
    }

    mutating func recordName(_ name: String, for ip: String) {
        visitors[ip]?.name = name
        visitors[ip]?.lookingUp = false
    }

    func name(for ip: String) -> String { visitors[ip]?.name ?? "" }

    private mutating func prune() {
        let cutoff = Date().addingTimeInterval(-Self.window)
        visitors = visitors.filter { $0.value.lastSeen > cutoff }
    }

    mutating func count() -> Int {
        prune()
        return visitors.count
    }

    mutating func infos() -> [ViewerInfo] {
        prune()
        return visitors.sorted { $0.value.lastSeen > $1.value.lastSeen }.map { ip, visitor in
            ViewerInfo(ip: ip, name: visitor.name ?? "", since: visitor.since)
        }
    }

    // 反查设备名（best-effort）。getnameinfo 走系统解析器：家用路由器常把客户端 DHCP 主机名登记进
    // 反向 DNS，故有时能拿到名字；iPhone 多只经 mDNS 注册、普通 PTR 常查不到 → 回 ""，由
    // 展示层回退完整 IP（摘要行则归入「N 人正在浏览」）。取首段去本地域后缀作友好显示。
    // 串行队列：NI_NAMEREQD 对无 PTR 的设备会阻塞到 DNS 超时；既然 best-effort、延迟无所谓，串行可
    // 避免多个陌生 IP 同时到达时派生一堆被阻塞的线程（已按 IP 去重）。
    private static let lookupQueue = DispatchQueue(label: "localshare.namelookup")
    static func reverseLookup(_ ip: String, completion: @escaping (String) -> Void) {
        lookupQueue.async {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { completion(""); return }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let r = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getnameinfo(sa, socklen_t(MemoryLayout<sockaddr_in>.size),
                                &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
                }
            }
            guard r == 0 else { completion(""); return }   // NI_NAMEREQD：无名即非 0
            let first = String(cString: host).split(separator: ".").first.map(String.init) ?? ""
            completion(Self.sanitizeDeviceName(first))
        }
    }

    // 设备名由 LAN 对端自报（DHCP/PTR），不可信：剔除控制字符与 RTL/隔离等格式码点——咖啡馆这类
    // 网络下对端可自命名塞 U+202E 之类做视觉欺骗。SwiftUI Text(String) 本不解释 markdown/HTML，
    // 故无注入，这里只是 host 自己屏幕上的观感加固；再限长兜底。
    private static func sanitizeDeviceName(_ raw: String) -> String {
        let bidi: Set<UInt32> = [0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
        let kept = raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && !bidi.contains($0.value) }
        return String(String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(40))
    }
}
