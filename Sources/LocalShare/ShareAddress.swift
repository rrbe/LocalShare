import Foundation

// 展示地址与扫码地址分开：访问码模式展示 origin，扫码仍携带完整凭证。
struct ShareAddress: Identifiable, Equatable {
    enum Kind: String {
        case localIP
        case localHostname
        case tailscaleMagicDNS
        case tailscaleIP
        case publicRelay
    }

    enum Scope {
        case localNetwork
        case tailscale
        case publicInternet
    }

    let kind: Kind
    let scope: Scope
    let url: String
    let qrURL: String
    var id: Kind { kind }

    init(kind: Kind, scope: Scope, url: String, qrURL: String? = nil) {
        self.kind = kind
        self.scope = scope
        self.url = url
        self.qrURL = qrURL ?? url
    }
}

// 地址是否可用取决于当前页面和相应网络的权限。局域网和 Tailscale 共用本地权限。
enum ShareAddressResolver {
    static func addresses(session: ShareSession, textPage: Bool, port: in_port_t,
                          localIP: String?, hostname: String?, relay: String?,
                          tailscale: TailscaleStatus?) -> [ShareAddress] {
        let text = textPage || session.selectedURLs.isEmpty
        let path = text ? "/ls/text" : session.entryPath
        let requiresInbox = text && session.sharedText == nil
        let localAvailable = !requiresInbox || session.textInboxEnabled
        var result: [ShareAddress] = []

        func appendLocal(_ host: String, kind: ShareAddress.Kind, scope: ShareAddress.Scope) {
            let origin = "http://\(host):\(port)"
            let qrURL = "\(origin)\(path)?t=\(session.token)"
            result.append(ShareAddress(kind: kind, scope: scope,
                                       url: session.accessCode == nil ? qrURL : origin, qrURL: qrURL))
        }

        if localAvailable, let localIP {
            appendLocal(localIP, kind: .localIP, scope: .localNetwork)
            if let hostname { appendLocal(hostname, kind: .localHostname, scope: .localNetwork) }
        }
        if let relay, !requiresInbox || session.remoteTextInboxEnabled {
            let base = relay.hasSuffix("/") ? String(relay.dropLast()) : relay
            result.append(ShareAddress(kind: .publicRelay, scope: .publicInternet, url: base + path))
        }
        if localAvailable, session.tailscaleAccessEnabled, let tailscale {
            if let name = tailscale.dnsName { appendLocal(name, kind: .tailscaleMagicDNS, scope: .tailscale) }
            appendLocal(tailscale.ipv4, kind: .tailscaleIP, scope: .tailscale)
        }
        return result
    }
}
