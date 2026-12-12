import Foundation

// 分享对象：整个文件夹、单个文件（扫码直接打开它，不暴露同目录其它文件），
// 或多个文件/目录（合成一个虚拟根列出这批项目，首段路径映射到对应真实 URL）。
enum Share {
    case directory(URL)
    case file(URL)
    case multiple([Item])

    // 多选模式下的一个被选项目：key 是它在虚拟根下占用的 URL 路径段。
    struct Item {
        let key: String
        let url: URL
        let isDir: Bool
    }

    init(_ urls: [URL]) {
        if urls.count == 1 {
            var directory: ObjCBool = false
            FileManager.default.fileExists(atPath: urls[0].path, isDirectory: &directory)
            self = directory.boolValue ? .directory(urls[0]) : .file(urls[0])
        } else {
            self = .multiple(Self.makeItems(urls))
        }
    }

    var urls: [URL] {
        switch self {
        case .file(let url), .directory(let url): return [url]
        case .multiple(let items): return items.map(\.url)
        }
    }

    var isEmpty: Bool {
        if case .multiple(let items) = self { return items.isEmpty }
        return false
    }

    var isDirectory: Bool {
        if case .directory = self { return true }
        return false
    }

    var isFile: Bool {
        if case .file = self { return true }
        return false
    }

    enum Route {
        case listing([Item])
        case file(URL)
        case tree(root: URL, relativePath: String)
    }

    // 普通浏览时单文件的任意路径均指向该文件；多选中只有目录能继续向下路由。
    func route(for path: String) -> Route? {
        switch self {
        case .file(let file):
            return .file(file)
        case .directory(let root):
            return .tree(root: root, relativePath: String(path.drop { $0 == "/" }))
        case .multiple(let items):
            let parts = path.split(separator: "/")
            guard let first = parts.first else { return .listing(items) }
            guard let item = items.first(where: { $0.key == first }) else { return nil }
            if item.isDir {
                return .tree(root: item.url, relativePath: parts.dropFirst().joined(separator: "/"))
            }
            return parts.count == 1 ? .file(item.url) : nil
        }
    }

    // 缩略图和批量下载只接受明确的文件路径。
    func fileURL(for path: String) -> URL? {
        let parts = path.split(separator: "/")
        guard path.hasPrefix("/"), !parts.isEmpty, !parts.contains("."), !parts.contains("..") else { return nil }
        if case .file(let file) = self, parts.count != 1 || parts[0] != file.lastPathComponent { return nil }
        switch route(for: path) {
        case .file(let url): return url.resolvingSymlinksInPath()
        case .tree(let root, let relativePath): return Self.resolveWithinRoot(root, relPath: relativePath)
        case .listing, nil: return nil
        }
    }

    // 由选中的 URL 列表构造有序项；key 取 lastPathComponent。多选通常同源一个父目录、兄弟项本不重名；
    // 仅对「跨目录拖拽」这类边角追加 -2/-3 后缀兜底，避免两项映射到同一 key 造成路由二义。
    static func makeItems(_ urls: [URL]) -> [Item] {
        let fm = FileManager.default
        var used = Set<String>()
        var items: [Item] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let base = url.lastPathComponent
            var key = base
            if used.contains(key) {
                let ext = (base as NSString).pathExtension
                let stem = (base as NSString).deletingPathExtension
                var n = 2
                repeat {
                    key = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
                    n += 1
                } while used.contains(key)
            }
            used.insert(key)
            items.append(Item(key: key, url: url, isDir: isDir.boolValue))
        }
        return items
    }

    // 浏览、上传、缩略图和批量下载共用。把 relPath 拼到 root 后标准化、
    // 解符号链接，结果必须仍落在 root 内（root 自身或其子路径）——杜绝 ../、绝对路径、以及指向
    // 外部的符号链接。安全则返回解析后的真实 URL，逃逸返回 nil。relPath 须已解码（上游已做
    // removingPercentEncoding，故 %2e%2e / ..%2f 解码成 .. 后同样被挡）。
    static func resolveWithinRoot(_ rootURL: URL, relPath: String) -> URL? {
        let rootPath = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let target = rootURL.appendingPathComponent(relPath).standardizedFileURL.resolvingSymlinksInPath()
        let targetPath = target.path
        guard targetPath == rootPath || targetPath.hasPrefix(rootPath + "/") else { return nil }
        return target
    }
}
