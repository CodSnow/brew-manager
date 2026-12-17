import Foundation
import AppKit

/// Docker 镜像、容器、数据卷与构建缓存查看及清理。
final class DockerCore {

    static let shared = DockerCore()

    private let fm = FileManager.default
    private let runner = ProcessRunner.shared

    private init() {}

    func dockerBinary() -> String? {
        for path in [
            "/usr/local/bin/docker",
            "/opt/homebrew/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker"
        ] {
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    private func vmDiskSize() -> Int64 {
        let home = NSHomeDirectory()
        for path in [
            "\(home)/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw",
            "\(home)/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.qcow2",
            "\(home)/.orbstack/data/data.img"
        ] {
            if fm.fileExists(atPath: path) {
                let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
                return Int64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? v?.fileSize ?? 0)
            }
        }
        return 0
    }

    // MARK: - 概览扫描

    func overview() -> DockerOverview {
        let hasApp = fm.fileExists(atPath: "/Applications/Docker.app")
        let vmSize = vmDiskSize()

        guard let bin = dockerBinary() else {
            return DockerOverview(
                installed: false, running: false, serverVersion: "", hasDockerApp: hasApp, vmDiskSize: vmSize,
                imagesSize: 0, imagesReclaimable: 0, imagesCount: 0,
                containersSize: 0, containersReclaimable: 0, containersCount: 0,
                volumesSize: 0, volumesReclaimable: 0, volumesCount: 0,
                buildCacheSize: 0, buildCacheReclaimable: 0,
                images: [], containers: [], volumes: [],
                errorMessage: "未检测到 docker 命令行工具"
            )
        }

        let verRes = try? runner.runTool(bin, ["info", "--format", "{{.ServerVersion}}"], timeout: 6)
        guard let verRes, verRes.succeeded else {
            let msg = verRes?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Docker Daemon 未启动"
            return DockerOverview(
                installed: true, running: false, serverVersion: "", hasDockerApp: hasApp, vmDiskSize: vmSize,
                imagesSize: 0, imagesReclaimable: 0, imagesCount: 0,
                containersSize: 0, containersReclaimable: 0, containersCount: 0,
                volumesSize: 0, volumesReclaimable: 0, volumesCount: 0,
                buildCacheSize: 0, buildCacheReclaimable: 0,
                images: [], containers: [], volumes: [],
                errorMessage: msg.isEmpty ? "Docker 服务未运行" : msg
            )
        }
        let serverVersion = verRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. 解析 docker system df --format json
        var imagesSize: Int64 = 0, imagesReclaim: Int64 = 0, imagesCount = 0
        var containersSize: Int64 = 0, containersReclaim: Int64 = 0, containersCount = 0
        var volumesSize: Int64 = 0, volumesReclaim: Int64 = 0, volumesCount = 0
        var buildSize: Int64 = 0, buildReclaim: Int64 = 0

        if let dfRes = try? runner.runTool(bin, ["system", "df", "--format", "json"], timeout: 15), dfRes.succeeded {
            for dict in parseJSONLines(dfRes.stdout) {
                let type = (dict["Type"] as? String ?? "").lowercased()
                let totalCount = Int(String(describing: dict["TotalCount"] ?? "0")) ?? 0
                let sz = Self.parseByteSize(dict["Size"] as? String ?? "0B")
                let rec = Self.parseByteSize(dict["Reclaimable"] as? String ?? "0B")
                switch type {
                case "images":
                    imagesSize = sz; imagesReclaim = rec; imagesCount = totalCount
                case "containers":
                    containersSize = sz; containersReclaim = rec; containersCount = totalCount
                case "local volumes":
                    volumesSize = sz; volumesReclaim = rec; volumesCount = totalCount
                case "build cache":
                    buildSize = sz; buildReclaim = rec
                default: break
                }
            }
        }

        // 2. 容器列表
        var containers: [DockerContainerInfo] = []
        var usedImages = Set<String>()
        if let psRes = try? runner.runTool(bin, ["ps", "-a", "--size", "--no-trunc", "--format", "json"], timeout: 15), psRes.succeeded {
            for dict in parseJSONLines(psRes.stdout) {
                let id = dict["ID"] as? String ?? ""
                let name = dict["Names"] as? String ?? id
                let image = dict["Image"] as? String ?? ""
                let state = (dict["State"] as? String ?? "").lowercased()
                let status = dict["Status"] as? String ?? ""
                let sizeText = dict["Size"] as? String ?? "0B"
                let (writable, virtualSz) = Self.parseContainerSize(sizeText)
                if !image.isEmpty { usedImages.insert(image) }
                containers.append(DockerContainerInfo(
                    id: id,
                    name: name,
                    image: image,
                    state: state,
                    status: status,
                    size: virtualSz > 0 ? virtualSz : writable,
                    writableSize: writable,
                    sizeText: sizeText
                ))
            }
        }

        // 3. 镜像列表
        var images: [DockerImageInfo] = []
        if let imgRes = try? runner.runTool(bin, ["images", "--no-trunc", "--format", "json"], timeout: 15), imgRes.succeeded {
            for dict in parseJSONLines(imgRes.stdout) {
                let id = dict["ID"] as? String ?? ""
                let repo = dict["Repository"] as? String ?? "<none>"
                let tag = dict["Tag"] as? String ?? "<none>"
                let created = dict["CreatedSince"] as? String ?? (dict["CreatedAt"] as? String ?? "")
                let sizeText = dict["Size"] as? String ?? "0B"
                let sz = Self.parseByteSize(sizeText)
                let dangling = (repo == "<none>" || tag == "<none>")
                let fullRef = "\(repo):\(tag)"
                let inUse = usedImages.contains(fullRef) || usedImages.contains(repo) || usedImages.contains(id)
                images.append(DockerImageInfo(
                    id: id,
                    repository: repo,
                    tag: tag,
                    createdSince: created,
                    size: sz,
                    sizeText: sizeText,
                    dangling: dangling,
                    inUse: inUse
                ))
            }
        }

        // 4. 数据卷详情（通过 docker system df -v --format json 获取精确占用与引用计数）
        var volumes: [DockerVolumeInfo] = []
        if let vdf = try? runner.runTool(bin, ["system", "df", "-v", "--format", "json"], timeout: 20),
           vdf.succeeded,
           let data = vdf.stdout.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let volList = root["Volumes"] as? [[String: Any]] {
            for v in volList {
                let name = v["Name"] as? String ?? ""
                let driver = v["Driver"] as? String ?? "local"
                let sz = Self.parseByteSize(v["Size"] as? String ?? "0B")
                let links = (v["Links"] as? NSNumber)?.intValue ?? 0
                volumes.append(DockerVolumeInfo(name: name, driver: driver, size: sz, links: links))
            }
        } else if let vls = try? runner.runTool(bin, ["volume", "ls", "--format", "json"], timeout: 10), vls.succeeded {
            for dict in parseJSONLines(vls.stdout) {
                let name = dict["Name"] as? String ?? ""
                let driver = dict["Driver"] as? String ?? "local"
                volumes.append(DockerVolumeInfo(name: name, driver: driver, size: -1, links: 0))
            }
        }

        return DockerOverview(
            installed: true,
            running: true,
            serverVersion: serverVersion,
            hasDockerApp: hasApp,
            vmDiskSize: vmSize,
            imagesSize: imagesSize,
            imagesReclaimable: imagesReclaim,
            imagesCount: images.isEmpty ? imagesCount : images.count,
            containersSize: containersSize,
            containersReclaimable: containersReclaim,
            containersCount: containers.isEmpty ? containersCount : containers.count,
            volumesSize: volumesSize,
            volumesReclaimable: volumesReclaim,
            volumesCount: volumes.isEmpty ? volumesCount : volumes.count,
            buildCacheSize: buildSize,
            buildCacheReclaimable: buildReclaim,
            images: images,
            containers: containers,
            volumes: volumes,
            errorMessage: ""
        )
    }

    // MARK: - 清理操作

    func runDockerAction(
        args: [String],
        onLine: @escaping (String) -> Void,
        completion: @escaping (Int32) -> Void
    ) {
        guard let bin = dockerBinary() else {
            onLine("未找到 docker 命令行工具")
            completion(127)
            return
        }
        guard ActionRunner.shared.acquireLock() else {
            onLine("已有操作正在进行，请稍后再试")
            completion(1)
            return
        }
        onLine("$ docker " + args.joined(separator: " "))
        runner.streamTool(bin, args, timeout: 600, environment: ProcessInfo.processInfo.environment, onLine: onLine) { code in
            ActionRunner.shared.releaseLock()
            completion(code)
        }
    }

    func startDockerDesktop() -> Bool {
        let path = "/Applications/Docker.app"
        guard fm.fileExists(atPath: path) else { return false }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
        return true
    }

    // MARK: - 解析辅助

    private func parseJSONLines(_ text: String) -> [[String: Any]] {
        var list: [[String: Any]] = []
        for line in text.split(separator: "\n") {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            list.append(obj)
        }
        return list
    }

    private static func parseContainerSize(_ text: String) -> (writable: Int64, virtualSz: Int64) {
        // 形如 "12.3MB (virtual 1.24GB)" 或 "0B"
        if let range = text.range(of: "(virtual ") {
            let left = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let right = String(text[range.upperBound...]).replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
            return (parseByteSize(left), parseByteSize(right))
        }
        return (parseByteSize(text), 0)
    }

    static func parseByteSize(_ raw: String) -> Int64 {
        // 去掉括号里的百分比（如 "1.24GB (82%)"）
        let cleaned = raw.split(separator: "(").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cleaned.isEmpty else { return 0 }

        var numStr = ""
        var unit = ""
        for ch in cleaned {
            if ch.isNumber || ch == "." {
                numStr.append(ch)
            } else if !ch.isWhitespace {
                unit.append(ch)
            }
        }
        guard let val = Double(numStr) else { return 0 }
        let mult: Double
        switch unit.lowercased() {
        case "tb", "tib": mult = 1024 * 1024 * 1024 * 1024
        case "gb", "gib": mult = 1024 * 1024 * 1024
        case "mb", "mib": mult = 1024 * 1024
        case "kb", "kib", "k": mult = 1024
        default: mult = 1
        }
        return Int64(val * mult)
    }
}
