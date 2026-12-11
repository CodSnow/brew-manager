import Foundation

/// 单个已安装软件包（formula 或 cask）
struct PackageInfo: Codable {
    var id: String
    var name: String
    var kind: String            // "formula" | "cask"
    var version: String
    var desc: String
    var homepage: String
    var size: Int64             // 字节；-1 表示尚未统计
    var path: String
    var extraPaths: [String]    // cask 应用本体等额外路径
    var pkgutilIDs: [String]    // pkg 类型 cask 的安装收据 ID
    var sizeMethod: String      // 体积统计口径：cellar / pkgutil / artifacts / caskroom
    var installedAt: Double?    // unix 时间戳
    var requested: Bool         // 是否为用户主动安装
    var outdated: Bool
    var pinned: Bool
    var dependencies: [String]  // 直接依赖（已安装）
    var dependents: [String]    // 反向依赖
    var isLeaf: Bool
    var caveats: String
    var uninstallable: Bool     // 是否允许在界面卸载
    var protectionReason: String
    var icon: String?           // 应用图标 PNG base64 data URL，无图标为 null
    var latestVersion: String   // 可升级到的目标版本，空表示无更新

    /// 体积展示用的默认值
    static func empty(id: String, name: String, kind: String) -> PackageInfo {
        PackageInfo(
            id: id, name: name, kind: kind, version: "", desc: "", homepage: "",
            size: -1, path: "", extraPaths: [], pkgutilIDs: [], sizeMethod: "",
            installedAt: nil, requested: false, outdated: false,
            pinned: false, dependencies: [], dependents: [], isLeaf: false,
            caveats: "", uninstallable: false, protectionReason: "", icon: nil,
            latestVersion: ""
        )
    }
}

/// 依赖簇：一个主动安装的包 + 它独占的依赖
struct ClusterInfo: Codable {
    var root: String
    var kind: String
    var size: Int64
    var members: [String]
    var exclusiveCount: Int
    var sharedCount: Int
    var uninstallable: Bool
}

/// 总览统计
struct Overview: Codable {
    var formulaCount: Int
    var caskCount: Int
    var totalSize: Int64
    var cellarSize: Int64
    var caskroomSize: Int64
    var cacheSize: Int64
    var outdatedCount: Int
    var leafCount: Int
    var requestedCount: Int
    var brewVersion: String
    var prefix: String
    var scannedAt: Double
    var sizeReady: Bool
}

/// 扫描结果快照，供卸载前二次校验
struct ScanSnapshot {
    var packages: [PackageInfo]
    var scannedAt: Date

    /// 始终基于最新 packages 构建，避免体积统计后索引过期
    var byName: [String: PackageInfo] {
        var map: [String: PackageInfo] = [:]
        for pkg in packages { map[pkg.name] = pkg }
        return map
    }
}

/// Python 运行环境（brew Python / conda base / conda env / 系统 Python）
struct PipEnvironment: Codable {
    var id: String            // 路径（唯一）
    var name: String          // 显示名
    var pythonPath: String    // python 可执行文件绝对路径
    var kind: String          // conda-base / conda-env / brew / system
    var knownPythonVersion: String  // 惰性探测前为空
}

/// 单个 pip 包
struct PipPackageInfo: Codable {
    var id: String
    var name: String
    var version: String
    var size: Int64
    var installer: String     // pip / conda / condapip / brew / unknown
    var uninstallable: Bool
    var protectionReason: String
    var outdated: Bool
    var latestVersion: String
}

/// pip 检查更新结果
struct PipOutdatedInfo: Codable {
    var name: String
    var version: String
    var latestVersion: String
}

/// npx 运行缓存条目（~/.npm/_npx/<hash>/）
struct NpxCacheEntry: Codable {
    var hash: String
    var packages: [String]   // 依赖的工具包名
    var size: Int64
    var modifiedAt: Double?
    var description: String
}

/// npm 下载缓存概览
struct NpmCacheOverview: Codable {
    var npxEntries: [NpxCacheEntry]
    var npxTotal: Int64
    var cacacheSize: Int64          // ~/.npm/_cacache（含下载缓存）
    var cacacheModifiedAt: Double?
    var globalPrefix: String        // npm prefix -g
    var globalProtected: Bool       // TeleAgent 运行时 → 保护
    var globalNote: String
}

/// Gitnexus 等工具的项目数据目录
struct ToolDataEntry: Codable {
    var tool: String        // gitnexus
    var projectName: String
    var projectPath: String
    var dataDir: String     // <project>/.gitnexus
    var size: Int64
    var indexedAt: String
    var valid: Bool         // 项目目录是否还存在
    var files: Int
    var nodes: Int
}

/// 清理预览条目
struct CleanupItem: Codable {
    var label: String
    var detail: String
    var reclaimable: Int64
}

struct CleanupPreview: Codable {
    var cleanupItems: [CleanupItem]
    var autoremoveItems: [CleanupItem]
    var autoremoveFormulae: [String]
    var cacheSize: Int64
}

/// 正常安装的桌面应用（非 Homebrew Cask 管理）
struct DesktopAppInfo: Codable {
    var id: String                  // .app 完整路径
    var name: String                // 磁盘名称（不含 .app）
    var displayName: String         // Info.plist 显示名称
    var bundleId: String            // CFBundleIdentifier
    var version: String             // CFBundleShortVersionString
    var buildVersion: String        // CFBundleVersion
    var path: String                // .app 完整路径
    var size: Int64                 // 字节；-1 表示尚未统计
    var installedAt: Double?        // 创建/修改时间戳
    var lastUsedAt: Double?         // 最近使用时间戳（kMDItemLastUsedDate）
    var source: String              // "appstore" | "sparkle" | "standalone"
    var appStoreId: String          // App Store adamId
    var feedURL: String             // Sparkle SUFeedURL
    var icon: String?               // 128px PNG base64 data URL
    var outdated: Bool
    var latestVersion: String
    var updateDownloadURL: String
    var requiresAdmin: Bool
    var uninstallable: Bool
    var protectionReason: String
    var isRunning: Bool
    var hasNativeUninstaller: Bool  // 是否检测到原厂卸载器/卸载脚本
}

/// 原厂自带卸载入口
struct NativeUninstallerInfo: Codable {
    var path: String
    var kind: String                // "app"（图形卸载器）| "script"（命令行/脚本）
    var label: String
}

/// 单个关联残留/依赖条目
struct DesktopAppArtifactItem: Codable {
    var path: String                // 路径或收据 ID
    var category: String            // "system" | "config" | "cache"
    var kind: String                // "launch-daemon" | "launch-agent" | "helper" | "system-lib" | "pkg-receipt" | "container" | "group-container" | "app-support" | "preferences" | "cache" | "temp" | "logs"
    var label: String
    var size: Int64
    var requiresAdmin: Bool
}

/// 网络扩展、VPN 与本地系统代理状态
struct DesktopAppNetworkInfo: Codable {
    var hasSystemExtension: Bool
    var hasNetworkExtension: Bool
    var vpnServices: [String]
    var localProxyActive: Bool
    var localProxyDetail: String
}

/// 应用关联的系统权限 / 隐私授权条目
struct DesktopAppPermissionItem: Codable {
    var id: String                  // 唯一标识，如 "tcc:LocalNetwork" / "tcc:All" / "notification"
    var service: String             // tccutil 服务名（如 "LocalNetwork"、"Camera"、"All"）或特殊标识
    var kind: String                // "tcc" | "notification" | "login-item"
    var label: String               // 权限名称
    var detail: String              // 权限用途说明或授权状态备注
    var status: String              // "granted"（已勾选允许）| "denied"（已拒绝）| "registered"（已注册/声明）
}

/// 桌面应用卸载预览
struct DesktopAppUninstallPreview: Codable {
    var id: String
    var name: String
    var path: String
    var bundleId: String
    var version: String
    var size: Int64
    var requiresAdmin: Bool
    var isRunning: Bool
    var blocked: Bool
    var reason: String
    var nativeUninstaller: NativeUninstallerInfo?
    var systemItems: [DesktopAppArtifactItem]
    var systemSize: Int64
    var configItems: [DesktopAppArtifactItem]
    var configSize: Int64
    var cacheItems: [DesktopAppArtifactItem]
    var cacheSize: Int64
    var permissions: [DesktopAppPermissionItem]
    var networkInfo: DesktopAppNetworkInfo
}

/// 垃圾清理单项（系统/浏览器/社交软件/下载目录/Brew）
struct CleanCategoryItem: Codable {
    var id: String                  // 唯一标识
    var category: String            // "system" | "browser" | "social" | "downloads" | "brew"
    var name: String                // 展示名
    var detail: String              // 说明
    var path: String                // 真实路径（brew 类为空或对应 cache 目录）
    var size: Int64                 // 字节；-1 表示尚未统计
    var safety: String              // "safe"（可再生缓存）| "caution"（含下载文件/接收文件，默认不勾选）
    var defaultChecked: Bool
    var cleanKind: String           // "trash-dir" | "trash-file" | "brew-cleanup" | "brew-autoremove"
    var extraFormulae: [String]     // brew-autoremove 时存放目标包列表
    var subType: String             // 下载文件夹子类型："installer" | "archive" | "media" | "document" | "folder" | "other" | ""
    var recommended: Bool           // 是否推荐清理（如安装包/压缩包）
    var modifiedAt: Double?         // 修改时间戳
    var appId: String?              // 所属应用标识（用于按应用分组）
    var appName: String?            // 所属应用展示名（如 "QQ"、"微信 (WeChat)"）
    var isRunning: Bool?            // 所属应用当前是否正在运行
    var score: Double?              // 推荐优先级打分 (0-100)
    var skipReason: String?         // 不自动推荐的原因（如 "应用运行中"、"24h 内活跃"）
}

/// 垃圾清理子项（应用缓存目录内的具体文件或子目录）
struct CleanChildItem: Codable {
    var id: String
    var name: String
    var path: String
    var size: Int64
    var isDir: Bool
    var modifiedAt: Double?
}

/// 垃圾清理扫描汇总
struct CleanScanOverview: Codable {
    var items: [CleanCategoryItem]
    var brewSkipped: [String]
    var totalSafeSize: Int64
    var totalCautionSize: Int64
}

/// Docker 镜像
struct DockerImageInfo: Codable {
    var id: String
    var repository: String
    var tag: String
    var createdSince: String
    var size: Int64
    var sizeText: String
    var dangling: Bool
    var inUse: Bool
}

/// Docker 容器
struct DockerContainerInfo: Codable {
    var id: String
    var name: String
    var image: String
    var state: String               // running | exited | created | paused
    var status: String
    var size: Int64                 // 虚拟/总占用字节
    var writableSize: Int64         // 可写层占用字节
    var sizeText: String
}

/// Docker 数据卷
struct DockerVolumeInfo: Codable {
    var name: String
    var driver: String
    var size: Int64                 // 字节（-1 表示未知）
    var links: Int                  // 被容器引用次数
}

/// Docker 空间与运行状态概览
struct DockerOverview: Codable {
    var installed: Bool
    var running: Bool
    var serverVersion: String
    var hasDockerApp: Bool
    var vmDiskSize: Int64           // Docker.raw 等磁盘文件实际占用
    var imagesSize: Int64
    var imagesReclaimable: Int64
    var imagesCount: Int
    var containersSize: Int64
    var containersReclaimable: Int64
    var containersCount: Int
    var volumesSize: Int64
    var volumesReclaimable: Int64
    var volumesCount: Int
    var buildCacheSize: Int64
    var buildCacheReclaimable: Int64
    var images: [DockerImageInfo]
    var containers: [DockerContainerInfo]
    var volumes: [DockerVolumeInfo]
    var errorMessage: String
}