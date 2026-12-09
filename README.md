# Brew Manager

一个用于管理本机 Homebrew 已安装软件的原生 macOS 应用：查看占用空间、安装路径、依赖关系，并在安全前提下卸载。

普通窗口应用，双击打开，关闭窗口即退出，不常驻后台。仅在检查桌面应用更新时才会访问 App Store / Sparkle 更新源。

## 功能

- **软件清单**：列出全部 formula 与 cask，默认按占用空间从大到小排序
- **空间统计**：并发统计每个包的真实磁盘占用；cask 统计 `/Applications` 应用本体，pkg 安装的应用通过 `pkgutil` 收据逐文件精确统计
- **安装路径**：展示 Cellar / Caskroom 真实路径，支持在 Finder 中显示与复制
- **依赖关系**：正向依赖与被依赖列表，全部由一次 `brew info --json=v2` 本地推导
- **依赖簇视图**：把「主动安装的包 + 它独占的依赖」聚合成一组，回答"卸载这个到底能省多少"
- **安全卸载**：卸载前展示影响面，被其他包依赖的包直接阻断，不使用 `--force` / `--zap`
- **升级**：详情页一键升级到目标版本；确认弹层会列出依赖此包的包并预告连带升级范围（Homebrew 7 升级单包时会连带处理 dependants），pkg 型应用走管理员授权
- **取消升级**：执行中可双击「取消升级」终止任务（先停下载子进程再停 brew，无孤儿进程）；已下载部分保留为断点，下次升级继续传
- **失败重试**：升级 / Python 包操作失败或被取消后，弹层直接提供「重试」按钮一键重跑，无需重新导航
- **npm / 工具缓存**：管理 npx 运行缓存（按工具列大小、逐条可删、删后自动重下）、npm 下载缓存（官方 `npm cache clean`）、gitnexus 等工具的项目数据目录（含注册表外的未注册缓存，删除前自动备份注册表并同步反注册）；TeleAgent 的 npm 全局目录标记为受保护
- **Python 包管理**：发现 brew Python、conda（base + 全部 env，含项目内嵌环境）与系统 Python；按需加载各环境 pip 包，支持卸载/升级用户自装包，conda、brew 依赖与 pip/setuptools/wheel 一律保护
- **桌面应用管理（v2.0.0 新增）**：扫描 /Applications 与 ~/Applications 中非 Homebrew 管理的桌面应用（含 App Store / iOS 移植应用），支持检查更新（iTunes Lookup / Sparkle Appcast）、更新与深度卸载。卸载弹窗逐项列出关联文件夹（~/Library、~/.config、容器、缓存、临时文件等）、后台服务与特权助手、系统权限（TCC）供勾选；默认移至废纸篓，可切换永久删除；内置多层防误删校验（SIP、com.apple.* 保护、白名单父目录、兄弟应用防误伤）。
- **清理**：`brew cleanup` 清理旧版本与下载缓存；孤立依赖逐包确认后卸载，自动跳过基础组件

## 构建

```bash
cd brew-manager
./build.sh            # 生成通用二进制 dist/Brew Manager.app（arm64 + x86_64，版本来自 VERSION 文件）
./build-dmg.sh        # 生成拖拽式安装包 dist/Brew Manager-<版本>.dmg（不编译代码，需先执行 ./build.sh）
./release.sh          # 一键产出 通用 .app → DMG → zip → SHA256SUMS.txt
./release.sh --publish  # 同上，并上传到当前仓库对应 tag 的 GitHub Release（需 gh 已登录）
```

### 版本号门禁

版本号遵循语义化版本（`主.次.修订`），唯一真源是根目录 `VERSION` 文件（如 `2.0.0`）：

- `build.sh` 构建时注入 Info.plist（`CFBundleShortVersionString` + 分钟级构建号），界面左下角版本号自动跟随
- `build-dmg.sh` 用它命名安装包
- 规则：不兼容/重大功能升主版本（2.0.0 → 3.0.0），新功能升次版本（2.0.0 → 2.1.0），修复升修订号（2.0.0 → 2.0.1）；`VERSION` 的改动需与对应代码同一次提交，发布时打 `v<版本>` tag

### 版本号变更后打包新 DMG

版本号有两处消费时机：`build-dmg.sh` **不编译代码**，只用 `VERSION` 给产物命名（`dist/Brew Manager-<版本>.dmg`），并把 dist 里已有的 app 重新签名后组装成拖拽式安装包；而 App 内 `Info.plist` 的版本是 `build.sh` **编译时**注入的。因此版本号变更后必须重跑 `build.sh`，否则会出现「DMG 文件名是新版本、关于页还是旧版本」的不一致。

标准三步：

```bash
cd brew-manager
echo "2.0.2" > VERSION   # ① 升版本号（规则见上，替换为本次发版实际版本）
./build.sh              # ② 重编译，新版本写入 Info.plist → dist/Brew Manager.app
./build-dmg.sh          # ③ 打安装包 → dist/Brew Manager-2.0.2.dmg
```

推荐用一键脚本替代（会先清空 dist 内旧 dmg / zip / SHA256SUMS，避免新旧版本混放）：

```bash
./release.sh              # build → DMG → zip → SHA256SUMS.txt，产物在 dist/
./release.sh --publish    # 同上并上传到 GitHub Release 的 v<版本> tag（需 gh 已登录）
```

注意：

- `build-dmg.sh` 要求 dist 里已有 `Brew Manager.app`（缺失直接退出），且用 `osascript` 驱动 Finder 摆放安装窗口图标，需在图形会话下运行；无图形会话时 DMG 生成可能失败（`release.sh` 会兜底仅发布 zip）
- 单独执行 `build-dmg.sh` 不清理旧版本安装包，新旧 dmg 会在 dist 中并存

DMG 安装包：双击打开，把 Brew Manager 拖入右侧 Applications 文件夹即完成安装。

> 注意：应用为本机 ad-hoc 签名。分发给别人时，对方首次打开可能提示"无法验证开发者"，
> 右键点按应用图标选择"打开"即可；没有 Apple Developer 账号时这是正常现象。

要求：macOS 13+、取苹果芯片、已安装 Command Line Tools（`swiftc` 可用）。

构建产物为 `dist/Brew Manager.app`，已做 ad-hoc 签名，可直接双击运行。

## 使用

| 操作 | 说明 |
| --- | --- |
| 搜索 | `⌘F` 聚焦，匹配名称、描述、路径、依赖名 |
| 查看详情 | 点击任意一行，右侧抽屉展示完整信息 |
| 排序 | 点击表头的「名称 / 占用 / 安装时间」 |
| 筛选 | 左侧边栏：全部、主动安装、依赖组件、可升级、可安全卸载、占用最大 |
| 切换视图 | 顶部「按包 / 按依赖簇」 |
| 刷新 | 右上角刷新按钮，重新扫描并统计 |
| 卸载 | 详情抽屉底部按钮，二次确认后执行，实时输出 brew 日志 |
| 清理 | 左下角「清理缓存与孤立依赖」 |

## 安全边界

- 只调用 `brew` 的只读查询与 `uninstall` / `cleanup`，参数以数组传入，不经过 shell
- 包名必须来自扫描结果，不接受任意输入
- 被其他已安装包依赖的 formula 直接阻断，不提供强制卸载入口
- `ca-certificates`、`openssl@3`、`pkgconf` 等基础组件不允许从界面卸载
- 孤立依赖清理按包逐个执行，并额外跳过 `python@*` 等运行时
- 同一时间只允许一个修改类任务，避免 brew 锁冲突
- pkg 类型 cask 需要管理员权限时，通过系统授权弹窗执行；用户取消则不做任何修改
- 全程只在本机运行，无数据外传（升级时的下载由 Homebrew / pip 自行完成）
- Python 操作只通过绝对路径的 python 解释器执行，绝不使用 PATH 里的 pip3；conda / condapip / brew 来源与安装来源未知的包一律阻断，仅 pip 自装包可卸载升级；检查更新需访问 PyPI，为手动触发
- 升级注意事项：Homebrew 7 升级单个包时会连带升级依赖它的包（`brew upgrade --help` 中 "dependants may also be upgraded"），确认弹层会列出这些包；任务执行中关闭窗口会弹确认，避免 brew 变成后台孤儿进程

## 技术说明

- Swift + AppKit + WKWebView，界面用 HTML/CSS/JS，无第三方依赖、无前端构建
- 一次 `brew info --json=v2 --installed` 取全量数据，本地构建正反向依赖图（避免逐包调用 `brew uses`）
- 体积统计使用 `FileManager` 枚举 + 8 路并发，`prefers-color-scheme` 自动跟随系统深浅色
- pkg 安装的 cask 读取 `/usr/sbin/pkgutil` 安装收据（`--pkg-info` + `--files`），按收据清单逐文件取磁盘分配大小，与 `du` 完全一致；收据缺失时自动回退

## 目录

```
brew-manager/
├── build.sh                 构建脚本
├── build-dmg.sh             DMG 安装包打包脚本
├── release.sh               一键发布脚本（通用 app / DMG / zip / SHA256）
├── Resources/
│   ├── Info.plist           Bundle 配置
│   ├── AppIcon.icns         应用图标
│   └── AppIcon-source.jpg   图标源图
├── src/
│   ├── main.swift           入口
│   ├── PipCore.swift        Python 环境发现与 pip 包管理
│   ├── NpmCore.swift        npx 缓存 / npm 下载缓存 / 工具数据目录管理
│   ├── AppDelegate.swift    窗口、WebView、JS 桥
│   ├── BrewCore.swift       brew 命令封装（绝对路径 + 参数数组）
│   ├── Models.swift         数据模型
│   ├── Scanner.swift        扫描、依赖图、体积统计
│   ├── Actions.swift        卸载、清理、影响预览
│   └── Resources/           界面文件
└── dist/                    构建产物
```

## 已知限制

- 通过 pkg 安装器分发的 cask，体积已通过 `pkgutil` 收据精确统计；但收据只反映安装时刻的清单，如果事后手工删除或移动了其中部分文件，数值会偏大（缺失文件在统计时自动跳过）
- 安装时间取自 Homebrew 记录，早期安装的包可能缺失
- 支持 Apple Silicon 与 Intel（通用二进制），最低 macOS 13

## 调试参数

```bash
# 强制深色模式
"dist/Brew Manager.app/Contents/MacOS/BrewManager" --dark

# 渲染界面并截图后退出（开发验证用）
"dist/Brew Manager.app/Contents/MacOS/BrewManager" --screenshot /tmp/ui.png
```

> AI生成
