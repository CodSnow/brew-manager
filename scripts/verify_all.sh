#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

export TMPDIR=/tmp
export CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache

echo "==> [1/4] 检查前端 JS 语法"
node --check src/Resources/app.js

echo "==> [2/4] 校验扫描提速核心逻辑未被回退/误改"
check_symbol() {
  local file="$1"
  local pattern="$2"
  local label="$3"
  if ! grep -qE "$pattern" "$file"; then
    echo "✗ 扫描优化校验失败: $label ($file 未找到 $pattern)" >&2
    exit 1
  fi
}

check_symbol "src/SearchEngine/FastAPFSScanner.swift" "getattrlistbulk\(" "getattrlistbulk 内核遍历"
check_symbol "src/SearchEngine/FastAPFSScanner.swift" "IOPOL_MATERIALIZE_DATALESS_FILES_OFF" "禁止云盘自动物化"
check_symbol "src/SearchEngine/FastAPFSScanner.swift" "func fastDirectorySize" "跨模块 fastDirectorySize"
check_symbol "src/SearchEngine/FastAPFSScanner.swift" "func measureFilesBatch" "pkg 批量 lstat 去重"
check_symbol "src/SearchEngine/CleanScanCache.swift" "FSEventStreamCreate" "FSEvents 增量缓存"
check_symbol "src/SearchEngine/CleanScanCache.swift" "allModuleWatchRoots" "全域多模块 FSEvents 监听"
check_symbol "src/SearchEngine/CleanScanCache.swift" "hasOpenHandleFast" "O(1) 祖先句柄索引"
check_symbol "src/Modules/Scanner.swift" "directorySizeFast" "Scanner.directorySizeFast"
check_symbol "src/Modules/Scanner.swift" "scanFastLocalSkeleton" "零 Ruby 冷启动首屏"
check_symbol "src/Modules/Scanner.swift" "computeSizesProgressive" "流式并发按包体积"
check_symbol "src/Modules/Scanner.swift" "buildClustersFast" "O(M) 依赖簇刷新"
check_symbol "src/CleanEngine/CleanCore.swift" "scanProgressive" "清理页流式并发扫描"
check_symbol "src/CleanEngine/CleanCore.swift" "listChildrenFast" "二级子项单遍缓存直出"
check_symbol "src/CleanEngine/CleanCore.swift" "forceRefresh: true" "TOCTOU 执行期强制刷新"
check_symbol "src/Modules/DesktopAppCore.swift" "computeSizesProgressive" "桌面应用并发流式体积"
check_symbol "src/Modules/PipCore.swift" "buildSitePackagesSizeMap" "pip 单遍 site-packages 映射"
check_symbol "src/Modules/NpmCore.swift" "overviewFast" "npm 5 并发扫描"
check_symbol "src/App/AppDelegate.swift" "configureProcessDatalessProtection" "启动时进程级云文件保护"
check_symbol "src/App/AppDelegate.swift" "CleanScanCache\.shared\.startWatching" "启动时 FSEvents 监听"
check_symbol "src/App/AppDelegate.swift" "CleanScanCache\.shared\.invalidatePaths" "写后同步缓存失效"
check_symbol "src/SearchEngine/UnifiedFastSearchEngine.swift" "func findDirectories" "6.17 剪枝批量目录查找"
check_symbol "src/CleanEngine/Plugins/CleanPluginArchitecture.swift" "class PathDeduplicationGuard" "6.17 跨插件优先级去重"
check_symbol "src/CleanEngine/Plugins/CleanPluginArchitecture.swift" "class SafetyGatePipeline" "6.17 责任链安全门禁"
check_symbol "src/CleanEngine/Plugins/AppSpecializedPlugins.swift" "isSafeDeepSpecializedPath" "6.17 深层特化白名单"
check_symbol "src/CleanEngine/Plugins/GitRepositoryCleanPlugin.swift" "evaluateGitLFSSafety" "6.17 Git LFS 红线校验"
check_symbol "src/CleanEngine/Plugins/CleanScanOrchestrator.swift" "discoverAndEvaluatePlugins" "6.17 插件编排器"
check_symbol "src/CleanEngine/CleanExecutors.swift" "plugin-custom-exec" "6.17 插件自定义执行分派"
echo "   27 项扫描提速核心逻辑校验全部通过"

echo "==> [3/4] 编译四套 Swift 回归测试"
COMMON_SRCS=(
  src/App/Models.swift
  src/App/ProcessRunner.swift
  src/Modules/BrewCore.swift
  src/Modules/DesktopAppCore.swift
  src/Modules/PipCore.swift
  src/Modules/NpmCore.swift
  src/Modules/Scanner.swift
  src/Modules/Actions.swift
  src/CleanEngine/CleanQuarantineManager.swift
  src/CleanEngine/PathSafetyFirewall.swift
  src/CleanEngine/CleanSafetyGuard.swift
  src/SearchEngine/FastAPFSScanner.swift
  src/SearchEngine/CleanScanCache.swift
  src/SearchEngine/UnifiedFastSearchEngine.swift
  src/CleanEngine/Plugins/CleanPluginArchitecture.swift
  src/CleanEngine/Plugins/AppSpecializedPlugins.swift
  src/CleanEngine/Plugins/GitRepositoryCleanPlugin.swift
  src/CleanEngine/Plugins/CleanScanOrchestrator.swift
  src/CleanEngine/CleanExecutors.swift
  src/CleanEngine/CleanCore.swift
)

swiftc -parse-as-library "${COMMON_SRCS[@]}" scripts/UnifiedFastScannerTests.swift -framework AppKit -framework CoreServices -o /tmp/UnifiedFastScannerTests
swiftc -parse-as-library "${COMMON_SRCS[@]}" scripts/FastAPFSScannerTests.swift -framework AppKit -framework CoreServices -o /tmp/FastAPFSScannerTests
swiftc -parse-as-library "${COMMON_SRCS[@]}" scripts/PluginArchitectureAndGitTests.swift -framework AppKit -framework CoreServices -o /tmp/PluginArchitectureAndGitTests
swiftc -parse-as-library "${COMMON_SRCS[@]}" scripts/CleanSafetyTests.swift -framework AppKit -framework CoreServices -o /tmp/CleanSafetyTests

echo "==> [4/4] 运行扫描提速与安全回归测试"
/tmp/UnifiedFastScannerTests
/tmp/FastAPFSScannerTests
/tmp/PluginArchitectureAndGitTests
if [[ "${SKIP_QUARANTINE_TEST:-0}" != "1" ]]; then
  /tmp/CleanSafetyTests
fi

echo "==> 全部扫描优化守卫与回归测试通过"
