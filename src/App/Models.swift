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

/// 扫描结果快照，供卸载前二次校验（预建不可变 byName 索引，消除每次访问 O(N) 重建）
struct ScanSnapshot {
    var packages: [PackageInfo] {
        didSet { rebuildIndex() }
    }
    var scannedAt: Date
    private(set) var byName: [String: PackageInfo]

    init(packages: [PackageInfo], scannedAt: Date) {
        self.packages = packages
        self.scannedAt = scannedAt
        var map: [String: PackageInfo] = [:]
        map.reserveCapacity(packages.count)
        for pkg in packages { map[pkg.name] = pkg }
        self.byName = map
    }

    private mutating func rebuildIndex() {
        var map: [String: PackageInfo] = [:]
        map.reserveCapacity(packages.count)
        for pkg in packages { map[pkg.name] = pkg }
        self.byName = map
    }

    mutating func applySizes(_ sizeByName: [String: Int64]) {
        var next = packages
        for i in next.indices {
            if let sz = sizeByName[next[i].name] {
                next[i].size = sz
            }
        }
        self.packages = next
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

/// 清理存储轨：quarantine（推荐默认：同卷 APFS 托管隔离区，免 FDA 一键撤销）| trash（系统废纸篓）| cli（不可逆命令行留痕）
enum CleanStorageMode: String, Codable {
    case quarantine
    case trash
    case cli
}

/// 撤销恢复遇到原路径已重建时的冲突处理策略
enum CleanRestoreConflictPolicy: String, Codable {
    case safeMerge          // 默认：保留应用新建的活跃文件，仅把缺失的历史文件合并补回
    case backupAndOverwrite // 高级：将当前新路径改名为 .bak-<ts> 后完整回滚隔离区原件
    case skipExisting       // 保守：原路径若已存在则跳过
}

/// 垃圾清理单项（系统/浏览器/应用/下载目录/Brew）
struct CleanCategoryItem: Codable {
    var id: String                  // 唯一标识
    var category: String            // "brew" | "browser" | "apps" | "system" | "downloads"
    var name: String                // 展示名
    var detail: String              // 说明
    var path: String                // 真实路径（brew-autoremove 为空）
    var size: Int64                 // 字节
    var safety: String              // "safe"（Tier 0）| "review"（Tier 1）| "caution"（Tier 2）
    var tier: Int                   // 0 = 99.99% 自动推荐白名单 | 1 = 按需深度清理 | 2 = 人工核对高敏区
    var defaultChecked: Bool        // 强制与 recommended 保持一致
    var cleanKind: String           // "skeleton-leaf-clean" | "trash-file" | "trash-dir" | "brew-cleanup" | "brew-cleanup-all" | "brew-autoremove"
    var extraFormulae: [String]     // brew-autoremove 目标包列表
    var subType: String             // 下载文件夹子类型或分组标签
    var recommended: Bool           // 是否允许默认自动推荐（仅 Tier 0 且全通过 6 重闸门才可为 true）
    var modifiedAt: Double?         // 顶层路径修改时间戳
    var latestLeafModifiedAt: Double? // 递归扫描出的最新叶文件修改时间戳（消除 APFS 父目录 mtime 盲区）
    var cooldownSeconds: Double     // 本项适用的叶级冷却期（秒）：缓存 72h–7d / 日志 14d / Brew 30d
    var appId: String?              // 真实所属应用标识（不再被 logs 强行覆写）
    var appName: String?            // 所属应用展示名
    var displayGroup: String?       // UI 分组标签（例如 "用户应用运行日志 (~/Library/Logs)"）
    var isRunning: Bool?            // 所属应用或关联 CLI/Sidecar/Daemon 是否运行中
    var hasOpenFileHandle: Bool     // 是否检测到同 UID 进程持有该目录下活跃 FD
    var isMountedImage: Bool        // 下载目录中的 DMG/ISO 是否处于挂载状态
    var canQuitAndClean: Bool       // 运行中时是否支持 UI 引导「安全退出应用后再清理」
    var score: Double?              // 推荐优先级打分 (0-100)
    var skipReason: String?         // 未自动推荐或被拦截的原因
    var appIcon: String? = nil      // 关联应用图标 Data URL（来自 .app Bundle）
}

/// Git 仓库缓存信息
struct GitRepoInfo: Codable {
    var id: String                  // 仓库根目录标准路径
    var name: String                // 项目名
    var path: String                // 仓库根目录
    var gitDirPath: String          // .git 目录路径
    var gitSize: Int64              // .git 占用总字节
    var packSize: Int64             // .git/objects 占用字节
    var lfsSize: Int64              // .git/lfs/objects 占用字节
    var lastCommitAt: Double?       // 最近提交时间戳
    var modifiedAt: Double?         // .git 修改时间戳
    var hasUncommitted: Bool        // 是否存在未提交改动
    var branch: String              // 当前分支
}

/// Git 仓库扫描汇总
struct GitScanOverview: Codable {
    var repos: [GitRepoInfo]
    var totalGitSize: Int64
    var searchFolders: [String]
    var defaultFolders: [String]
    var customFolders: [String]
    var scanDurationMs: Int
}

/// Git 仓库两阶段流式扫描事件
struct GitScanStreamEvent: Codable {
    var phase: String               // "skeleton" | "progress"
    var generation: UInt64
    var done: Int
    var total: Int
    var skeletonRepos: [GitRepoInfo]?
    var partialRepos: [GitRepoInfo]?
    var defaultFolders: [String]?
    var customFolders: [String]?
}

/// 垃圾清理子项（展开目录后的具体文件或子目录）
struct CleanChildItem: Codable {
    var id: String
    var name: String
    var path: String
    var size: Int64
    var isDir: Bool
    var modifiedAt: Double?
    var latestLeafModifiedAt: Double?
    var hasOpenFileHandle: Bool
    var isProtectedObject: Bool     // 软链/Socket/Dataless/SIP/替身，UI 禁用勾选
    var skipReason: String?
}

/// 流式扫描阶段事件（通过 window.__brew.stream 推送至前端，首屏 <150ms）
struct CleanScanStreamEvent: Codable {
    var phase: String               // "skeleton" | "item" | "progress" | "cancelled"
    var generation: UInt64
    var done: Int
    var total: Int
    var item: CleanCategoryItem?
    var skeletonItems: [CleanCategoryItem]?
    var partialSizes: [String: Int64]? = nil
    var partialModifiedAt: [String: Double]? = nil
    var removedIds: [String]? = nil
}

/// 垃圾清理扫描汇总
struct CleanScanOverview: Codable {
    var items: [CleanCategoryItem]
    var brewSkipped: [String]
    var totalSafeSize: Int64        // Tier 0 推荐可释放体积
    var totalReviewSize: Int64      // Tier 1 按需深度清理体积
    var totalCautionSize: Int64     // Tier 2 人工核对高敏区体积
    var quarantineSize: Int64       // 当前隔离区暂存总占用（待清空才释放物理空间）
    var quarantineBatchCount: Int   // 隔离区可撤销批次数
    var expiredQuarantineCount: Int // 超过 7 天提醒清空的批次数
    var hasFullDiskAccess: Bool     // 是否具备 FDA（用于提示废纸篓直回能力）
    var permissionDeniedCount: Int     // 遇到 EACCES/EPERM 无法读取的目录数（诚实标注，不静默报 0B）
    var permissionDeniedPaths: [String]// 受限目录样本路径（最多 20 条）
    var datalessFileCount: Int         // 跳过的 iCloud/FileProvider 无数据云文件数（本地按 0B 计）
    var sharedCloneBytes: Int64        // 与其他 APFS 克隆共享的字节数（防体积虚高误导）
    var downloadsIncluded: Bool        // 本次扫描是否已包含 ~/Downloads（支持懒加载防 TCC 弹窗）
    var scanDurationMs: Int            // 本次扫描总耗时（毫秒）
    var scanGeneration: UInt64         // 单调递增扫描代数（前端丢弃过期流消息）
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

// MARK: - 事务隔离区、历史清单与急救恢复模型

struct BrewRemovedRecord: Codable {
    var name: String
    var version: String
}

struct CleanTransactionItem: Codable {
    var entryId: String             // 单条记录唯一 ID
    var itemId: String              // 关联 CleanCategoryItem.id
    var appId: String?
    var appName: String?
    var category: String
    var originalPath: String        // 清理前完整路径
    var parentDirectory: String     // 所在父目录（供急救箱重建目录骨架）
    var storedPath: String          // 隔离区实际路径，或捕获到的 ~/.Trash 真实 resultingItemURL.path
    var storageMode: CleanStorageMode
    var size: Int64
    var wasDirectory: Bool
    var posixPermissions: Int       // 原条目 POSIX 权限位（如 0o644 / 0o755）
    var parentPermissions: Int      // 原父目录 POSIX 权限位（供骨架自愈）
    var status: String              // "active" | "restored" | "purged"
    var restoredAt: Double?
}

struct CleanTransactionBatch: Codable {
    var batchId: String             // 格式：clean-YYYYMMDD-HHmmss-<uuid8>
    var createdAt: Double
    var storageMode: CleanStorageMode
    var totalSize: Int64
    var itemCount: Int
    var status: String              // "active" | "partial_restored" | "restored" | "purged"
    var items: [CleanTransactionItem]
    var brewRemovedFormulae: [BrewRemovedRecord] // 供通道 C 生成 brew install 还原命令
    var cliCommands: [String]       // 记录执行过的不可逆 CLI 命令
    var summary: String
}

struct CleanQuarantineSummary: Codable {
    var totalSize: Int64
    var activeBatchCount: Int
    var expiredBatchCount: Int
    var quarantineRoot: String
    var batches: [CleanTransactionBatch]
}

struct CleanRestoreResult: Codable {
    var batchId: String
    var restoredCount: Int
    var mergedCount: Int
    var skippedCount: Int
    var failedCount: Int
    var requiresFinderPutBack: Bool // 废纸篓模式且无 FDA 时为 true
    var finderRevealPaths: [String] // 已在访达中选中的废纸篓路径
    var messages: [String]
}

struct CleanFirstAidResult: Codable {
    var appName: String
    var recreatedDirs: [String]
    var permissionIssues: [String]
    var suggestedFixCommand: String // 若检出 root:staff 等属主异常，给出精确一键复制命令
    var messages: [String]
}

struct CleanPrecheckRunningApp: Codable {
    var appId: String
    var appName: String
    var bundleId: String
    var pids: [Int32]
    var affectedItemIds: [String]
    var canGracefullyQuit: Bool
}