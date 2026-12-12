import Foundation

// 无界面运行模式（LS_HEADLESS=1）：仅启动 FileServer 并阻塞，供测试/自动化使用。
// 通过环境变量配置：
//   LS_FOLDER   要服务的单个文件/文件夹（与 LS_FOLDERS 二选一）
//   LS_FOLDERS  多项：以 ':' 或换行分隔的多个路径（走多选虚拟根）
//   LS_TOKEN    访问令牌（选填，默认 testtoken）
//   LS_PORT     端口（选填，默认 8080）
//   LS_UPLOAD   置 1 开启访客上传（仅单文件夹分享生效）
//   LS_BIND     仅绑该 IPv4 地址（选填；默认绑全部接口）
//   LS_TEXT     分享一段文本（可单独，也可与 LS_FOLDER(S) 共存）；纯文本时 URL 直指 /ls/text
//   LS_RECV     置 1 开启收文本（收件箱）；无任何分享内容时 URL 直指 /ls/text（收发合一，退化成纯发送页）
//   LS_RECV_LOG 收到文本时把原文追加进该文件（以 0x01 分隔），供冒烟测回读校验
//   LS_REMOTE   置 1 启动远程 Agent；局域网权限不变
//   LS_REMOTE_AUTH 内部转发请求的身份令牌（冒烟专用，默认随机）
//   LS_REMOTE_RECV 置 1 开启远程收文本，默认关闭
//   LS_REMOTE_SERVER / LS_REMOTE_KEY 连接自托管 Server；LS_REMOTE_REGISTER=1 测试自动注册，凭证只存内存
//   LS_ACCESS_CODE 短访问码（选填）；设置后无 token 的浏览器导航显示 /ls/join 加入页
//   LS_TAILSCALE 置 1 放行来自 Tailscale 100.64/10 的请求（默认拒绝）
enum HeadlessServer {
    @MainActor private static var smokeRemoteAgent: RemoteAgent?

    static func run() {
        let env = ProcessInfo.processInfo.environment
        let token = env["LS_TOKEN"] ?? "testtoken"
        let port = in_port_t(env["LS_PORT"].flatMap { Int($0) } ?? 8080)
        let text = env["LS_TEXT"].flatMap { $0.isEmpty ? nil : $0 }
        let recvOn = env["LS_RECV"] == "1"
        let remoteOn = env["LS_REMOTE"] == "1"

        let paths: [String]
        if let multi = env["LS_FOLDERS"] {
            paths = multi.split(whereSeparator: { $0 == ":" || $0 == "\n" }).map(String.init)
        } else if let single = env["LS_FOLDER"] {
            paths = [single]
        } else if text != nil || recvOn || env["LS_REMOTE_RECV"] == "1" {
            paths = []   // 纯文本分享 / 只收文本：无文件项
        } else {
            FileHandle.standardError.write(Data((L.hsEnvMissing(Lang.systemDefault) + "\n").utf8))
            exit(2)
        }

        let urls = paths.map { URL(fileURLWithPath: $0) }
        let accessCode = env["LS_ACCESS_CODE"].flatMap { $0.isEmpty ? nil : $0 }
        var session = ShareSession(files: Share(urls), token: token, accessCode: accessCode)
        session.sharedText = text
        session.textInboxEnabled = recvOn
        session.remoteTextInboxEnabled = env["LS_REMOTE_RECV"] == "1"
        session.tailscaleAccessEnabled = env["LS_TAILSCALE"] == "1"
        session.setUploadAllowed(env["LS_UPLOAD"] == "1")
        let server = FileServer(session: session, remoteRequestToken: env["LS_REMOTE_AUTH"] ?? Token.generate())
        server.listenAddress = env["LS_BIND"]   // nil → 全部接口（默认）
        if let logPath = env["LS_RECV_LOG"] {
            server.onReceiveText = { rt in   // socket 线程：把原文追加进日志文件，供冒烟测回读
                let chunk = Data((rt.text + "\u{1}").utf8)
                if let h = FileHandle(forWritingAtPath: logPath) {
                    h.seekToEndOfFile(); h.write(chunk); try? h.close()
                } else {
                    try? chunk.write(to: URL(fileURLWithPath: logPath))
                }
            }
        }
        do {
            let bound = try server.start(preferredPorts: [port])
            // 传递文本（发文本 / 只收文本）一律直指 /ls/text（收发合一，与 GUI 共用入口规则）。
            let path: String
            if urls.isEmpty, text != nil || recvOn || session.remoteTextInboxEnabled { path = "/ls/text" }
            else { path = "/" }
            print("LS_URL http://127.0.0.1:\(bound)\(path)?t=\(token)")
            if remoteOn,
               let address = env["LS_REMOTE_SERVER"], let serverURL = URL(string: address),
               env["LS_REMOTE_KEY"]?.isEmpty == false || env["LS_REMOTE_REGISTER"] == "1" {
                Task { @MainActor in
                    let agent = RemoteAgent()
                    smokeRemoteAgent = agent
                    agent.onStateChange = { status, error in
                        if let error { print("LS_REMOTE_ERROR \(error)"); fflush(stdout) }
                        if status == .connected { print("LS_REMOTE_CONNECTED"); fflush(stdout) }
                    }
                    agent.onShareURLChange = { url in
                        if let url { print("LS_REMOTE_URL \(url)"); fflush(stdout) }
                    }
                    agent.connect(serverURL: serverURL, enrollmentKey: env["LS_REMOTE_KEY"] ?? "",
                                  localBaseURL: URL(string: "http://127.0.0.1:\(bound)")!,
                                  localToken: token, deviceName: "Headless Smoke",
                                  lang: Lang.systemDefault, persistCredential: false, localRelayToken: server.remoteRequestToken,
                                  receivingText: session.remoteTextInboxEnabled, automaticRegistration: env["LS_REMOTE_REGISTER"] == "1")
                }
            }
            fflush(stdout)
        } catch {
            FileHandle.standardError.write(Data((LStr.hsStartFailed("\(error)", Lang.systemDefault) + "\n").utf8))
            exit(1)
        }
        RunLoop.main.run()
    }

    // CLI 前台模式（`localshare --headless <路径>…`）：随机 token、局域网地址、终端二维码。
    // 与上面的 LS_HEADLESS 环境变量路径并存：脚本/自动化继续用固定 token 的老路径，互不干扰。
    // 注意：参数刻意收具体端口数组而非 Optional——Swift 6.2.4 的 -O 在「枚举载荷 Optional →
    // 本函数内构造数组 → 传入 start」这条链上会错编出垃圾数组指针（release 必崩，debug 正常），
    // 把 Optional 的展开挪到调用方可绕开。改这里务必用 release 构建重跑 --port/无 --port 冒烟。
    static func runForeground(urls: [URL], preferredPorts: [in_port_t]) {
        let token = Token.generate()
        let session = ShareSession(files: Share(urls), token: token)
        let server = FileServer(session: session)
        do {
            let bound = try server.start(preferredPorts: preferredPorts)
            let ip = NetworkInfo.privateIPv4Interfaces().first?.ip
            if ip == nil {
                FileHandle.standardError.write(Data((L.hsNoLan(Lang.systemDefault) + "\n").utf8))
            }
            // 单文件分享直链该文件（与 GUI 共用入口规则）。
            let path = session.entryPath
            let url = "http://\(ip ?? "127.0.0.1"):\(bound)\(path)?t=\(token)"
            print("LS_URL \(url)")
            // 二维码只在交互终端打印；输出被管道接走时保持纯文本，方便脚本取 URL。
            if isatty(STDOUT_FILENO) != 0 {
                if let qr = QRCode.ansi(for: url) { print("\n\(qr)") }
                print(L.hsScanHint(Lang.systemDefault))
            }
            fflush(stdout)
        } catch {
            FileHandle.standardError.write(Data((LStr.hsStartFailed("\(error)", Lang.systemDefault) + "\n").utf8))
            exit(1)
        }
        RunLoop.main.run()
        exit(0)
    }
}
