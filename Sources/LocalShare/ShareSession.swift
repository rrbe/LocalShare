import Foundation

// AppState 持有当前会话，FileServer 在一次加锁内接收值快照。只在选文件时分配虚拟路径。
struct ShareSession {
    // 保留原始选择供票据和历史使用。虚拟根只分配当前存在的项目。
    private(set) var selectedURLs: [URL]
    private(set) var files: Share
    private(set) var token: String
    private(set) var accessCode: String?
    private(set) var permission = Permission()
    var sharedText: String?
    var textInboxEnabled = false
    var remoteTextInboxEnabled = false
    var tailscaleAccessEnabled = false

    init(files: Share = .multiple([]), token: String = Token.generate(), accessCode: String? = nil) {
        selectedURLs = files.urls
        self.files = files
        self.token = token
        self.accessCode = accessCode
    }

    mutating func replaceFiles(_ urls: [URL]) {
        rotateCredentials()
        selectedURLs = urls
        files = Share(urls)
        permission.add = false
    }

    mutating func clearContent() {
        replaceFiles([])
        sharedText = nil
    }

    mutating func stopTextTransfer() {
        sharedText = nil
        textInboxEnabled = false
        remoteTextInboxEnabled = false
    }

    mutating func rotateCredentials(useAccessCode: Bool? = nil) {
        token = Token.generate()
        accessCode = (useAccessCode ?? (accessCode != nil)) ? AccessCode.generate() : nil
    }

    mutating func setUploadAllowed(_ allowed: Bool) {
        permission.add = allowed && files.isDirectory
    }

    // 单文件附带文本时展示虚拟根，文件直链仍然有效。目录和多选的映射保持原样。
    var share: Share {
        if case .file(let url) = files, sharedText != nil {
            return .multiple([.init(key: url.lastPathComponent, url: url, isDir: false)])
        }
        return files
    }

    var entryPath: String {
        if files.isEmpty && (sharedText != nil || textInboxEnabled) { return "/ls/text" }
        if case .file(let url) = share,
           let name = url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
            return "/" + name
        }
        return "/"
    }
}
