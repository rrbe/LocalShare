import Foundation
import Darwin   // inet_pton
import Swifter

// 基于 Swifter 的只读静态文件服务。
// 全部逻辑放进单个 middleware 闭包（永远返回 response），绕开 router。
// 安全：① token 鉴权（query 或 cookie）；② 防目录穿越（路径解析后必须仍在所选文件夹内）。
final class FileServer {
    // 多选虚拟根的显示名（列表页 H1 / 面包屑根）。多选无共同磁盘根，故给个中性名。仅网页用，按请求语言。
    static func multipleRootName(_ lang: Lang) -> String { lang == .zh ? "分享内容" : "Shared items" }

    private let server = HttpServer()
    private let archiveLock = NSLock()
    private let thumbnails = ThumbnailStore()

    // 监听地址：nil = 绑定全部接口（0.0.0.0，默认）——回环可达、对网络切换鲁棒，headless/CLI 与冒烟
    // 测试都走这条。设为某块网卡的私网 IPv4 时，socket 只绑那一个地址，分享便仅在该网络可见
    // （headless 的 LS_BIND）。Swifter 原生支持，无须 fork（见 start）。
    var listenAddress: String?

    // 请求按会话取快照。先在锁外准备文件映射，凭证、内容和权限一起生效。
    private let lock = NSLock()
    private var session: ShareSession
    private var presence = ViewerPresence()
    let remoteRequestToken: String

    func apply(_ next: ShareSession) {
        lock.withLock {
            if next.token != session.token {
                presence = ViewerPresence()
                joinAttempts = [:]
                thumbnails.clear()
            }
            session = next
        }
    }

    // 每存好一个文件回调一次（socket 线程）；GUI 用它提示「新收到」，设置方自行 hop 主线程。
    var onUpload: ((URL) -> Void)?

    // 每收到一段文本回调一次（socket 线程）；GUI 用它入收件箱 + 提示未读，设置方自行 hop 主线程。
    var onReceiveText: ((ReceivedText) -> Void)?

    // 单条文本上限（远小于上传的 500MB）。Swifter 进 middleware 前已把 body 整段读进内存，故同上传只能
    // 事后拒绝；总数上限（收件箱满挤旧）由 AppState 把关——两道一起才挡得住「刷一堆不超单条限的消息撑爆内存」。
    static let textInboxLimit = 64 * 1024

    // 文本在虚拟根列表里的条目显示名：取首个非空行截断（约 60 字），整段纯空白回退由列表页兜底。
    // 用 .newlines 在 unicode 标量层切分——Swift 把 CRLF 视作单个 Character，按 Character 比较会漏掉 \r\n。
    static func textPreview(_ text: String) -> String {
        let firstNonBlank = text.components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return String(firstNonBlank.trimmingCharacters(in: .whitespaces).prefix(60))
    }

    // Swifter 在进 middleware 前已把请求体整段读进内存（HttpParser.readBody），上限只能事后
    // 拒绝、省掉 multipart 的二次拷贝；前端先行拦截超限文件。流式/分片上传是 v1.5 的事。
    static let uploadLimit = 500 * 1024 * 1024

    // token-302 重建剩余 query 时用：从 urlQueryAllowed 去掉在 query 里有分隔含义的字符，
    // 免得某个参数值里的 & = + ? # ; 把 302 的 Location 拆出额外参数（保真，非安全问题）。
    private static let queryComponentAllowed: CharacterSet = {
        var s = CharacterSet.urlQueryAllowed
        s.remove(charactersIn: "&=+?#;")
        return s
    }()

    // 短码只有约 30 bits，必须把在线猜测压到很低。每个来源一分钟最多失败 5 次；成功或凭证轮换即清零。
    private struct JoinAttempts { var startedAt: Date; var failures: Int }
    private var joinAttempts: [String: JoinAttempts] = [:]
    private static let joinAttemptWindow: TimeInterval = 60
    private static let joinAttemptLimit = 5

    // 访客按 IP 计数，设备名只反查局域网来源。旧会话的异步结果随凭证一起失效。
    private func touchPresence(_ ip: String?, lookupName: Bool, token: String) {
        guard let ip, !ip.isEmpty else { return }
        let needsLookup = lock.withLock {
            session.token == token && presence.touch(ip, lookupName: lookupName)
        }
        if needsLookup {
            ViewerPresence.reverseLookup(ip) { [weak self] name in
                guard let self else { return }
                self.lock.withLock {
                    if self.session.token == token { self.presence.recordName(name, for: ip) }
                }
            }
        }
    }

    func activeViewers() -> Int { lock.withLock { presence.count() } }
    func activeViewerInfos() -> [ViewerInfo] { lock.withLock { presence.infos() } }

    init(session: ShareSession, remoteRequestToken: String = Token.generate()) {
        self.session = session
        self.remoteRequestToken = remoteRequestToken
        server.middleware.append { [weak self] req in
            self?.handle(req) ?? .internalServerError
        }
    }

    // 依次尝试偏好端口；都占用则随机高位端口。返回实际绑定端口，全失败抛错。
    @discardableResult
    func start(preferredPorts: [in_port_t]) throws -> in_port_t {
        // 监听地址若非合法 IPv4：Swifter 的 inet_pton 会静默失败、sin_addr 保持 0 即 INADDR_ANY——
        // 非法 LS_BIND 会静默退化为 INADDR_ANY，与调用者意图相反，因此提前抛错。
        if let addr = listenAddress {
            var probe = in_addr()
            guard inet_pton(AF_INET, addr, &probe) == 1 else {
                throw NSError(domain: "FileServer", code: -2,
                              userInfo: [NSLocalizedDescriptionKey: LStr.invalidBindAddress(addr, Lang.systemDefault)])
            }
        }
        // nil → INADDR_ANY（全接口）；非 nil → 只绑该 IPv4。forceIPv4 取 listenAddressIPv4。
        server.listenAddressIPv4 = listenAddress
        var lastError: Error?
        let candidates = preferredPorts + (0..<20).map { _ in in_port_t(Int.random(in: 49152...65535)) }
        for port in candidates {
            do {
                try server.start(port, forceIPv4: true)
                return port
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(domain: "FileServer", code: -1)
    }

    func stop() { thumbnails.clear(); server.stop() }

    // MARK: - 请求处理

    func handle(_ req: HttpRequest, afterAuthentication: () -> Void = {}) -> HttpResponse {
        let snapshot = lock.withLock { session }
        // Tailscale 开关是网络边界，必须先于访问码和 token 鉴权；即使拿着有效链接，关闭后也立即拒绝。
        guard Self.allowsClient(address: req.address, tailscaleAccessEnabled: snapshot.tailscaleAccessEnabled) else {
            return htmlResponse(403, "Forbidden", Self.forbiddenPage(
                Lang.fromAcceptLanguage(req.headers["accept-language"])))
        }
        let token = snapshot.token
        let remoteMode = req.headers["x-localshare-relay"] == remoteRequestToken
        let recvOn = remoteMode ? snapshot.remoteTextInboxEnabled : snapshot.textInboxEnabled
        let clientAddress = remoteMode ? req.headers[RemoteRequestPolicy.clientIPHeader.lowercased()] : req.address
        // 网页语言逐请求决定：按浏览器 Accept-Language，与原生 app 设置无关。往下穿进每个 HTML 生产者。
        let lang = Lang.fromAcceptLanguage(req.headers["accept-language"])
        // 收件箱开启：listing 页（同上传表单的出现条件）多挂一张「发文本给电脑」表单。每请求取一次快照。
        let viaQuery = req.queryParams.first { $0.0 == "t" }?.1 == token
        let viaCookie = cookieValue("ls_token", in: req.headers["cookie"]) == token

        // 访问码入口必须先于 token guard：它的职责就是在没有 token 时换取 Cookie。只开放一个固定 POST，
        // 其它未鉴权 POST 仍保持 403；正确码不出现在 Location、Cookie 或日志里。
        if req.method == "POST", req.path == "/ls/join", snapshot.accessCode != nil {
            return handleJoin(req: req, lang: lang)
        }
        guard viaQuery || viaCookie else {
            // 手输网址是浏览器导航；访问码开启时给加入页。curl/资源请求仍返回 403，避免把错误响应
            // 从明确的鉴权失败悄悄改成 HTML 200。
            if snapshot.accessCode != nil, req.method == "GET",
               (req.headers["accept"] ?? "").contains("text/html") {
                return htmlResponse(200, "OK", AccessCodePage.html(lang: lang),
                                    extra: ["Cache-Control": "no-store"])
            }
            return htmlResponse(403, "Forbidden", Self.forbiddenPage(lang))
        }
        if remoteMode && !RemoteRequestPolicy.accepts(method: req.method, path: req.path, receivingText: recvOn) {
            return jsonResponse(405, "Method Not Allowed", errorJSON(L.remoteReadOnly(lang)), extra: [:])
        }
        if remoteMode, clientAddress.map(RemoteRequestPolicy.isValidClientIP) != true {
            return jsonResponse(400, "Bad Request", errorJSON(L.remoteInvalidRequest(lang)), extra: [:])
        }
        // 经 query 放行且尚无（有效）cookie 时，种会话 cookie，后续资源请求免带 token。
        // 不设 Max-Age：随浏览器会话走；token 轮换后旧值反正立即失效。页面 JS 不读它，HttpOnly。
        var extra: [String: String] = [:]
        if viaQuery, !viaCookie {
            extra["Set-Cookie"] = "ls_token=\(token); Path=/; SameSite=Lax; HttpOnly"
        }

        // 鉴权通过的每个请求都刷新该 IP 的活跃时间（含心跳与下载中的请求）。
        touchPresence(clientAddress, lookupName: !remoteMode, token: token)
        // Allow tests to rotate the share at the authenticated request boundary.
        afterAuthentication()

        // 已经有有效 Cookie 却打开 /ls/join 时直接回当前分享入口，不再重复要求输入短码。
        if req.method == "GET", req.path == "/ls/join" {
            return .raw(302, "Found", ["Location": snapshot.entryPath, "Cache-Control": "no-store"], nil)
        }

        // 心跳/在线数端点（保留路径，优先于分享内容命中；分享里恰好有 ls/ping 的概率可忽略）。
        // req.path 不含 query（Swifter 用 URLComponents.path），精确比较即可。
        if req.path == "/ls/ping" {
            var h = extra
            h["Cache-Control"] = "no-store"
            return jsonResponse(200, "OK", #"{"viewers":\#(activeViewers())}"#, extra: h)
        }

        if req.method == "GET", req.path == "/ls/thumbnail" {
            return handleThumbnail(req, snapshot: snapshot, extra: extra)
        }

        // token 清洗：浏览器首次经 ?t= 进入（尚无 cookie、cookie 已在 extra 里种好）时，立刻 302 到
        // 去掉 ?t= 的同一路径——token 不在地址栏/浏览历史里停留，followed 请求带 cookie 鉴权。
        // 仅限浏览器导航（Accept 含 text/html）：curl/脚本、壳页 ?raw=1 取文、图片等子请求（Accept */*）
        // 不受影响，照旧直接拿内容。目录无斜杠会再经下游 301 补斜杠，多一跳但只在首访发生。
        if viaQuery, !viaCookie, !remoteMode, req.method == "GET",
           (req.headers["accept"] ?? "").contains("text/html") {
            let rest = req.queryParams.filter { $0.0 != "t" }.map { kv in
                let k = kv.0.addingPercentEncoding(withAllowedCharacters: Self.queryComponentAllowed) ?? kv.0
                let v = kv.1.addingPercentEncoding(withAllowedCharacters: Self.queryComponentAllowed) ?? kv.1
                return "\(k)=\(v)"
            }.joined(separator: "&")
            var h = extra
            h["Location"] = rest.isEmpty ? req.path : "\(req.path)?\(rest)"
            return .raw(302, "Found", h, nil)
        }

        // 注意：Swifter 的 path 解析有 bug，req.path 仍保留一层百分号编码，需手动解码再落地到文件系统。
        // 解码后用于「防穿越 / 面包屑显示」；301 的 Location 仍用 req.path（保持编码，浏览器再请求即可）。
        let decodedPath = req.path.removingPercentEncoding ?? req.path

        // Markdown 预览的内容协商：浏览器导航（Accept 含 text/html）发预览壳页；curl、脚本与
        // 壳页自身的取文 fetch（Accept */*）拿原始文件；?raw=1 为显式逃生门（页角「查看原文」）。
        let rawRequested = req.queryParams.contains { $0.0 == "raw" && $0.1 == "1" }
        let wantsViewer = !rawRequested && (req.headers["accept"] ?? "").contains("text/html")

        if req.method == "GET", req.path == "/ls/text" {
            return serveText(snapshot: snapshot, viewer: wantsViewer, canReceiveText: recvOn,
                             lang: lang, extra: extra, remoteMode: remoteMode)
        }

        // 旧版「只收文本」二维码曾直指 /ls/send；现已并入 /ls/text（收发合一）。保留此路径做 302 兼容，
        // 让老二维码/书签仍能落地（cookie 已在 token 清洗步种好，跟随重定向即可鉴权）。
        if req.method == "GET", req.path == "/ls/send" {
            var h = extra
            h["Location"] = "/ls/text"
            return .raw(302, "Found", h, nil)
        }

        // 收文本（保留路径，先于上传拦截）：POST /ls/text 投递一段文本到收件箱。开关关 → 403；
        // 超单条上限 → 413；空白 → 400。落库与未读由 onReceiveText 交给 AppState。
        if req.method == "POST", req.path == "/ls/text" {
            return handleReceiveText(req: req, clientAddress: clientAddress, lang: lang, extra: extra, enabled: recvOn)
        }

        if req.method == "POST", req.path == "/ls/download" {
            return handleBatchDownload(req, snapshot: snapshot, lang: lang, extra: extra)
        }

        // 访客上传：POST 到当前浏览的目录。开关关 / 非文件夹分享一律拒绝（先于单文件分支拦截，
        // 否则单文件模式下 POST 会拿到文件本体）。
        if req.method == "POST" {
            return handleUpload(decodedPath: decodedPath, req: req, lang: lang, extra: extra,
                                share: snapshot.share, enabled: snapshot.permission.add && !remoteMode)
        }

        return serveFiles(snapshot: snapshot, encodedPath: req.path, decodedPath: decodedPath,
                          viewer: wantsViewer, canReceiveText: recvOn, lang: lang, extra: extra,
                          range: req.headers["range"], remoteMode: remoteMode)
    }

    static func allowsClient(address: String?, tailscaleAccessEnabled: Bool) -> Bool {
        guard let address, NetworkInfo.isTailscaleIPv4(address) else { return true }
        return tailscaleAccessEnabled
    }

    private enum JoinResult { case accepted(token: String, path: String), invalid, limited }

    private func handleJoin(req: HttpRequest, lang: Lang) -> HttpResponse {
        guard req.body.count <= 64,
              let raw = Self.formValue("code", in: req.body) else {
            return htmlResponse(401, "Unauthorized", AccessCodePage.html(lang: lang, error: .invalid),
                                extra: ["Cache-Control": "no-store"])
        }
        switch checkAccessCode(raw, address: req.address) {
        case .accepted(let token, let path):
            return .raw(302, "Found", [
                "Set-Cookie": "ls_token=\(token); Path=/; SameSite=Lax; HttpOnly",
                "Location": path,
                "Cache-Control": "no-store"
            ], nil)
        case .invalid:
            return htmlResponse(401, "Unauthorized", AccessCodePage.html(lang: lang, error: .invalid),
                                extra: ["Cache-Control": "no-store"])
        case .limited:
            return htmlResponse(429, "Too Many Requests", AccessCodePage.html(lang: lang, error: .limited),
                                extra: ["Cache-Control": "no-store", "Retry-After": "60"])
        }
    }

    private func checkAccessCode(_ candidate: String, address: String?) -> JoinResult {
        let key = address ?? "unknown"
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        guard let expected = session.accessCode else { return .invalid }
        var attempts = joinAttempts[key] ?? JoinAttempts(startedAt: now, failures: 0)
        if now.timeIntervalSince(attempts.startedAt) >= Self.joinAttemptWindow {
            attempts = JoinAttempts(startedAt: now, failures: 0)
        }
        guard attempts.failures < Self.joinAttemptLimit else { return .limited }
        if AccessCode.normalize(candidate) == AccessCode.normalize(expected) {
            joinAttempts.removeValue(forKey: key)
            return .accepted(token: session.token, path: session.entryPath)
        }
        attempts.failures += 1
        joinAttempts[key] = attempts
        return .invalid
    }

    private static func formValue(_ key: String, in body: [UInt8]) -> String? {
        let raw = String(decoding: body, as: UTF8.self)
        for pair in raw.split(separator: "&", omittingEmptySubsequences: false) {
            let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { continue }
            let name = String(fields[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            if name == key {
                return String(fields[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
        }
        return nil
    }

    private func handleThumbnail(_ req: HttpRequest, snapshot: ShareSession, extra: [String: String]) -> HttpResponse {
        // Swifter leaves one encoded layer in query values too; decode the logical path once.
        guard let path = req.queryParams.first(where: { $0.0 == "path" })?.1.removingPercentEncoding else {
            return .badRequest(nil)
        }
        let generation = thumbnails.generation
        guard lock.withLock({ session.token == snapshot.token }) else { return .forbidden }
        guard let url = snapshot.share.fileURL(for: path),
              let data = thumbnails.thumbnail(for: url, generation: generation) else {
            return .raw(404, "Not Found", extra.merging(["Cache-Control": "no-store", "Content-Length": "0"]) { _, new in new }, nil)
        }
        let stillAuthorized = lock.withLock { session.token == snapshot.token && thumbnails.generation == generation }
        guard stillAuthorized else { return .forbidden }
        var headers = extra
        headers["Content-Type"] = "image/jpeg"
        headers["Content-Length"] = String(data.count)
        headers["X-Content-Type-Options"] = "nosniff"
        // Keep auth and invalidation server-side; a new share must not reuse a browser-cached image.
        headers["Cache-Control"] = "no-store"
        return .raw(200, "OK", headers) { writer in try writer.write(data) }
    }

    private func handleBatchDownload(_ req: HttpRequest, snapshot: ShareSession, lang: Lang,
                                     extra: [String: String]) -> HttpResponse {
        guard req.body.count <= 262144,
              let json = Self.formValue("paths", in: req.body),
              let data = json.data(using: .utf8),
              let paths = try? JSONDecoder().decode([String].self, from: data),
              !paths.isEmpty, paths.count <= BatchDownload.maxFiles else {
            return htmlResponse(400, "Bad Request", L.webReadFailed(lang), extra: extra)
        }
        guard archiveLock.try() else {
            return htmlResponse(429, "Too Many Requests", L.webReadFailed(lang), extra: extra)
        }
        defer { archiveLock.unlock() }
        guard lock.withLock({ session.token == snapshot.token }) else { return .forbidden }
        do {
            let archive = try BatchDownload(paths: paths, share: snapshot.share)
            var headers = extra
            headers["Content-Type"] = "application/zip"
            headers["Content-Disposition"] = "attachment; filename=LocalShare.zip"
            headers["Content-Length"] = String(try archive.url.resourceValues(forKeys: [.fileSizeKey]).fileSize!)
            headers["Cache-Control"] = "no-store"
            headers["X-Content-Type-Options"] = "nosniff"
            return .raw(200, "OK", headers) { writer in
                let handle = try FileHandle(forReadingFrom: archive.url)
                defer { try? handle.close() }
                while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
                    try writer.write(chunk)
                }
            }
        } catch {
            return htmlResponse(400, "Bad Request", L.webReadFailed(lang), extra: extra)
        }
    }

    private func serveText(snapshot: ShareSession, viewer: Bool, canReceiveText: Bool, lang: Lang,
                           extra: [String: String], remoteMode: Bool) -> HttpResponse {
        let text = snapshot.sharedText ?? ""
        if !text.isEmpty {
            if viewer {
                // 与文件共存时显示返回分享根目录的面包屑；纯文本分享不显示。
                var crumbs: String? = nil
                let rootName: String?
                switch snapshot.share {
                case .directory(let root): rootName = root.lastPathComponent
                case .file(let file): rootName = file.lastPathComponent
                case .multiple(let items): rootName = items.isEmpty ? nil : Self.multipleRootName(lang)
                }
                if let rootName {
                    crumbs = DirectoryListing.breadcrumb(requestPath: "/" + L.webText(lang),
                                                         rootName: rootName, navigationPath: "/ls/text")
                }
                return htmlResponse(200, "OK", TextViewer.html(text: text, requestPath: "/ls/text", crumbs: crumbs,
                                                                canUpload: false, canReceiveText: canReceiveText, lang: lang, remoteMode: remoteMode), extra: extra)
            }
            return plainTextResponse(text, extra: extra)
        }
        if canReceiveText {
            return htmlResponse(200, "OK", SendText.html(lang: lang), extra: extra)
        }
        return htmlResponse(404, "Not Found", Self.notFoundPage(lang), extra: extra)
    }

    private func serveFiles(snapshot: ShareSession, encodedPath: String, decodedPath: String, viewer: Bool,
                            canReceiveText: Bool, lang: Lang, extra: [String: String],
                            range: String?, remoteMode: Bool) -> HttpResponse {
        let share = snapshot.share
        let rootName: String
        if case .directory(let root) = share { rootName = root.lastPathComponent }
        else { rootName = Self.multipleRootName(lang) }
        let canUpload = snapshot.permission.add && !remoteMode
        let target: URL
        switch share.route(for: decodedPath) {
        case .listing(let items):
            let entries = items.map { (name: $0.key, url: $0.url, isDir: $0.isDir) }
            let html = DirectoryListing.html(items: entries, rootName: rootName,
                                             textPreview: snapshot.sharedText.map(Self.textPreview),
                                             canReceiveText: canReceiveText, canBatchDownload: !remoteMode,
                                             lang: lang, remoteMode: remoteMode)
            return htmlResponse(200, "OK", html, extra: extra)
        case .file(let file):
            guard FileManager.default.fileExists(atPath: file.path) else {
                return htmlResponse(404, "Not Found", Self.notFoundPage(lang), extra: extra)
            }
            let crumbs: String?
            if case .multiple = share {
                crumbs = DirectoryListing.breadcrumb(requestPath: decodedPath, rootName: rootName)
            } else {
                crumbs = nil
            }
            return contentResponse(file, requestPath: decodedPath, viewer: viewer, crumbs: crumbs,
                                   canUpload: false, canReceiveText: canReceiveText, lang: lang,
                                   extra: extra, range: range, remoteMode: remoteMode)
        case .tree(let root, let relativePath):
            guard let resolved = Share.resolveWithinRoot(root, relPath: relativePath) else {
                return htmlResponse(403, "Forbidden", Self.forbiddenPage(lang))
            }
            target = resolved
        case nil:
            return htmlResponse(404, "Not Found", Self.notFoundPage(lang), extra: extra)
        }
        let targetPath = target.path

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: targetPath, isDirectory: &isDir) else {
            return htmlResponse(404, "Not Found", Self.notFoundPage(lang), extra: extra)
        }

        if isDir.boolValue {
            // 无 trailing slash 的目录先 301 加斜杠，保证 index.html 里的相对资源能正确解析
            if !encodedPath.hasSuffix("/") {
                var headers = extra
                headers["Location"] = encodedPath + "/"
                return .raw(301, "Moved Permanently", headers, nil)
            }
            let indexURL = target.appendingPathComponent("index.html")
            if fm.fileExists(atPath: indexURL.path) {
                return fileResponse(indexURL, lang: lang, extra: extra, range: range)
            }
            let html = DirectoryListing.html(directory: target, requestPath: decodedPath,
                                             rootName: rootName, canUpload: canUpload,
                                             canReceiveText: canReceiveText, canBatchDownload: !remoteMode,
                                             textPreview: decodedPath == "/" ? snapshot.sharedText.map(Self.textPreview) : nil, lang: lang, remoteMode: remoteMode)
            return htmlResponse(200, "OK", html, extra: extra)
        }

        let crumbs = DirectoryListing.breadcrumb(requestPath: decodedPath, rootName: rootName)
        return contentResponse(target, requestPath: decodedPath, viewer: viewer, crumbs: crumbs,
                               canUpload: canUpload, canReceiveText: canReceiveText,
                               lang: lang, extra: extra, range: range, remoteMode: remoteMode)
    }

    // 可预览类型（md/json/csv）且浏览器导航 → 预览壳页（与文件同 URL，相对引用天然成立）；
    // 其余发文件本体。新增预览类型只需在此登记，壳页骨架见 PreviewPage。
    private func contentResponse(_ url: URL, requestPath: String, viewer: Bool, crumbs: String?,
                                 canUpload: Bool, canReceiveText: Bool, lang: Lang, extra: [String: String],
                                 range: String? = nil, remoteMode: Bool = false) -> HttpResponse {
        if viewer, let html = Self.previewHTML(url, requestPath: requestPath, crumbs: crumbs,
                                               canUpload: canUpload, canReceiveText: canReceiveText, lang: lang, remoteMode: remoteMode) {
            return htmlResponse(200, "OK", html, extra: extra)
        }
        return fileResponse(url, lang: lang, extra: extra, range: range)
    }

    private static func previewHTML(_ url: URL, requestPath: String, crumbs: String?,
                                    canUpload: Bool, canReceiveText: Bool, lang: Lang, remoteMode: Bool) -> String? {
        let name = url.lastPathComponent
        switch url.pathExtension.lowercased() {
        case "md", "markdown":
            return MarkdownViewer.html(fileName: name, requestPath: requestPath, crumbs: crumbs,
                                       canUpload: canUpload, canReceiveText: canReceiveText, lang: lang, remoteMode: remoteMode)
        case "json", "geojson":
            return JsonViewer.html(fileName: name, requestPath: requestPath, crumbs: crumbs,
                                   canUpload: canUpload, canReceiveText: canReceiveText, lang: lang, remoteMode: remoteMode)
        case "csv", "tsv":
            return CsvViewer.html(fileName: name, requestPath: requestPath, crumbs: crumbs,
                                  canUpload: canUpload, canReceiveText: canReceiveText, lang: lang, remoteMode: remoteMode)
        default:
            return nil
        }
    }

    // MARK: - 收文本处理

    // POST /ls/text（手机→Mac）：收一段纯文本投递进收件箱。请求体即原文（text/plain，前端 fetch 直接发
    // textarea 内容，不走表单编码——免去 + / % 的歧义，body.count 即字节数，单条上限判得干净）。
    // 安全：闸门 textInboxEnabled 把关；超 textInboxLimit → 413；去首尾空白后为空 → 400。
    // 收到的文本经 onReceiveText 交 AppState（socket 线程，设置方 hop 主线程入收件箱）；FileServer 不存列表。
    // 文本本身不回显进任何服务页（仅在 Mac 端 SwiftUI Text 里显示，天然不执行），故无须额外转义。
    private func handleReceiveText(req: HttpRequest, clientAddress: String?, lang: Lang,
                                   extra: [String: String], enabled: Bool) -> HttpResponse {
        guard enabled else {
            return jsonResponse(403, "Forbidden", errorJSON(L.recvDisabled(lang)), extra: extra)
        }
        guard req.body.count <= Self.textInboxLimit else {
            return jsonResponse(413, "Payload Too Large", errorJSON(L.recvOverLimit(lang)), extra: extra)
        }
        let raw = String(decoding: req.body, as: UTF8.self)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return jsonResponse(400, "Bad Request", errorJSON(L.recvEmpty(lang)), extra: extra)
        }
        let ip = clientAddress ?? ""
        let name = lock.withLock { presence.name(for: ip) }   // 反查到则带设备名，否则展示层回退 IP
        onReceiveText?(ReceivedText(text: trimmed, ip: ip, name: name, date: Date()))
        return jsonResponse(200, "OK", #"{"ok":true}"#, extra: extra)
    }

    // MARK: - 上传处理

    // POST multipart/form-data → 写入访客当前浏览的目录。
    // 安全：开关 + 仅 .directory 分享；目标目录过与读取同一套防穿越校验；
    // 文件名只取末段并清洗；重名 -2 兜底（同 makeItems 策略）；先写临时文件再原子换名。
    private func handleUpload(decodedPath: String, req: HttpRequest, lang: Lang, extra: [String: String],
                              share: Share, enabled: Bool) -> HttpResponse {
        guard enabled, case .directory(let rootURL) = share else {
            return jsonResponse(403, "Forbidden", errorJSON(L.upDisabled(lang)), extra: extra)
        }
        guard req.body.count <= Self.uploadLimit else {
            return jsonResponse(413, "Payload Too Large", errorJSON(L.upOverLimit(lang)), extra: extra)
        }

        // 落点目录：同 serveFiles 的防穿越判据（共用 resolveWithinRoot）
        let rel = String(decodedPath.drop { $0 == "/" })
        guard let target = Share.resolveWithinRoot(rootURL, relPath: rel) else {
            return jsonResponse(403, "Forbidden", errorJSON(L.upPathDenied(lang)), extra: extra)
        }
        let targetPath = target.path
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: targetPath, isDirectory: &isDir), isDir.boolValue else {
            return jsonResponse(404, "Not Found", errorJSON(L.upDirMissing(lang)), extra: extra)
        }

        let fileParts = req.parseMultiPartFormData().filter { $0.fileName != nil }
        var saved: [String] = []
        for part in fileParts {
            guard let name = Self.sanitizeFileName(part.fileName) else { continue }
            let dest = Self.availableURL(in: target, name: name)
            do {
                // itemReplacementDirectory 保证与目标同卷，moveItem 才是原子换名而非跨卷拷贝
                let tmpDir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: target, create: true)
                let tmp = tmpDir.appendingPathComponent(UUID().uuidString)
                try Data(part.body).write(to: tmp)
                try fm.moveItem(at: tmp, to: dest)
            } catch {
                return jsonResponse(500, "Internal Server Error", errorJSON(L.upWriteFailed(lang)), extra: extra)
            }
            Self.markQuarantine(dest)
            saved.append(dest.lastPathComponent)
            onUpload?(dest)
        }
        guard !saved.isEmpty else {
            return jsonResponse(400, "Bad Request", errorJSON(L.upNoFiles(lang)), extra: extra)
        }
        let names = saved.map { "\"\(Self.jsonEscape($0))\"" }.joined(separator: ",")
        return jsonResponse(200, "OK", #"{"saved":[\#(names)]}"#, extra: extra)
    }

    // 文件名清洗：只取末段（防 ../ 与绝对路径）、剔除控制符、":" 换 "-"（Finder 的路径分隔）；
    // 点开头（隐藏文件）、空名、"."/".." 一律拒绝。
    // 末了给「浏览器作为顶层文档打开时会执行其中脚本」的扩展名（HTML/SVG 家族）追加 .txt 去势：
    // 访客上传的内容落在分享源（http://本机:端口）下，若以 text/html、image/svg+xml 原样发出会被
    // 当成同源页面执行脚本（存储型 XSS）；尤其传一个 index.html 会顶替目录列表页、别人点进该目录
    // 即零点击中招。改名后落地为 text/plain，保留文件本体但不再执行、也不会成为目录默认页。
    // 仅作用于访客上传路径；分享者自己放进文件夹的静态站点经 .directory 直接服务、不过此函数，
    // 故「分享一个含 index.html 的站点目录」照常工作，不受影响。
    static func sanitizeFileName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var name = (raw as NSString).lastPathComponent
        name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.hasPrefix(".") else { return nil }
        if executableDocExtensions.contains((name as NSString).pathExtension.lowercased()) {
            name += ".txt"
        }
        return name
    }

    // 浏览器把它当顶层文档打开时会执行内嵌脚本的类型（HTML/SVG 家族）。访客上传命中即去势。
    private static let executableDocExtensions: Set<String> = [
        "html", "htm", "xhtml", "xht", "shtml", "svg", "svgz", "mht", "mhtml",
    ]

    // 给访客上传落地的文件打上 com.apple.quarantine 隔离属性：分享者之后在 Finder 双击时，与
    // 「从浏览器下载的文件」享同等 Gatekeeper 待遇（弹来源确认 / 触发公证校验），降低被诱导直接
    // 打开局域网他人投放文件的风险。纯 setxattr（libSystem），不引包外 dylib；best-effort，失败
    // 不影响上传成功。值格式：<flags>;<hex 时间戳>;<来源 agent>;<UUID>。
    private static func markQuarantine(_ url: URL) {
        let stamp = String(format: "%lx", UInt(max(0, Date().timeIntervalSince1970)))
        let value = "0181;\(stamp);LocalShare;\(UUID().uuidString)"
        _ = value.withCString { v in
            url.path.withCString { p in
                setxattr(p, "com.apple.quarantine", v, strlen(v), 0, 0)
            }
        }
    }

    // 目标已存在则在扩展名前追加 -2/-3…（与 Share.makeItems 的 key 兜底同款策略）。
    static func availableURL(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var n = 2
        repeat {
            let next = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            candidate = dir.appendingPathComponent(next)
            n += 1
        } while fm.fileExists(atPath: candidate.path)
        return candidate
    }

    private static func jsonEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    // 上传错误 JSON：{"error":"<已本地化文案>"}，文案经 jsonEscape 兜底（现有文案本无引号，仍防御）。
    private func errorJSON(_ message: String) -> String {
        #"{"error":"\#(Self.jsonEscape(message))"}"#
    }

    private func jsonResponse(_ code: Int, _ reason: String, _ json: String, extra: [String: String]) -> HttpResponse {
        var headers = extra
        headers["Content-Type"] = "application/json"
        headers["X-Content-Type-Options"] = "nosniff"
        let body = Data(json.utf8)
        return .raw(code, reason, headers) { writer in try? writer.write(body) }
    }

    private func fileResponse(_ url: URL, lang: Lang, extra: [String: String], range: String? = nil) -> HttpResponse {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let size = try? handle.seekToEnd() else {
            return htmlResponse(404, "Not Found", Self.notFoundPage(lang), extra: extra)
        }
        var headers = extra
        headers["Content-Type"] = Mime.contentType(forExtension: url.pathExtension)
        // 关掉浏览器的 MIME 猜测兜底：一律按上面声明的类型处理。已正确声明类型的文件照常内联显示，
        // 未知类型本就回退 octet-stream 下载——nosniff 只是确保它不会被某些浏览器猜成 HTML 执行。
        headers["X-Content-Type-Options"] = "nosniff"
        headers["Accept-Ranges"] = "bytes"
        var start: UInt64 = 0, length = size
        var partial = false
        if let range, range.hasPrefix("bytes="), !range.contains(",") {
            guard let bounds = Self.byteRange(range, size: size) else {
                try? handle.close()
                headers["Content-Range"] = "bytes */\(size)"
                headers["Content-Length"] = "0"
                return .raw(416, "Range Not Satisfiable", headers, nil)
            }
            start = bounds.lowerBound
            length = bounds.upperBound - start + 1
            partial = true
            headers["Content-Range"] = "bytes \(start)-\(bounds.upperBound)/\(size)"
        }
        headers["Content-Length"] = String(length)
        return .raw(partial ? 206 : 200, partial ? "Partial Content" : "OK", headers) { writer in
            defer { try? handle.close() }
            try handle.seek(toOffset: start)
            var remaining = length
            while remaining > 0 {
                guard let chunk = try handle.read(upToCount: Int(min(remaining, 65536))), !chunk.isEmpty else { break }
                try writer.write(chunk)
                remaining -= UInt64(chunk.count)
            }
        }
    }

    static func byteRange(_ value: String, size: UInt64) -> ClosedRange<UInt64>? {
        guard size > 0, value.hasPrefix("bytes=") else { return nil }
        let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = UInt64(parts[1]), suffix > 0 else { return nil }
            return (size - min(size, suffix))...(size - 1)
        }
        guard let start = UInt64(parts[0]), start < size else { return nil }
        let end: UInt64
        if parts[1].isEmpty { end = size - 1 }
        else {
            guard let parsed = UInt64(parts[1]), parsed >= start else { return nil }
            end = min(parsed, size - 1)
        }
        return start...end
    }

    // 分享文本的原文响应（?raw=1 / curl）：text/plain；带 Content-Length 让客户端显示进度、知道何时收完。
    private func plainTextResponse(_ text: String, extra: [String: String]) -> HttpResponse {
        var headers = extra
        headers["Content-Type"] = "text/plain; charset=utf-8"
        headers["X-Content-Type-Options"] = "nosniff"
        let body = Data(text.utf8)
        headers["Content-Length"] = String(body.count)
        return .raw(200, "OK", headers) { writer in try? writer.write(body) }
    }

    private func htmlResponse(_ code: Int, _ reason: String, _ html: String, extra: [String: String] = [:]) -> HttpResponse {
        var headers = extra
        headers["Content-Type"] = "text/html; charset=utf-8"
        headers["X-Content-Type-Options"] = "nosniff"
        return .raw(code, reason, headers) { writer in
            try? writer.write(Data(html.utf8))
        }
    }

    private func cookieValue(_ key: String, in header: String?) -> String? {
        guard let header else { return nil }
        for pair in header.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == key { return kv[1] }
        }
        return nil
    }

    private static func forbiddenPage(_ lang: Lang) -> String {
        """
        <!doctype html><html lang="\(lang.htmlLang)"><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <body style="font-family:-apple-system,sans-serif;text-align:center;padding:48px 24px;color:#444">
        <h2>\(L.webForbiddenTitle(lang))</h2><p>\(L.webForbiddenBody(lang))</p></body></html>
        """
    }

    private static func notFoundPage(_ lang: Lang) -> String {
        "<!doctype html><html lang=\"\(lang.htmlLang)\"><meta charset=\"utf-8\"><h2>404</h2><p>\(L.webFileNotFound(lang))</p></html>"
    }
}
