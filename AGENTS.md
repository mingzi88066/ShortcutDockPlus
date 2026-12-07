# ShortcutDockPlus — 这个工作区怎么构建

「快捷指令面板 Plus」：CCSupport 的 Control Center 模块，包 `com.shortcutdock.plus`。

- bundle：`<bootstrap>/Library/ControlCenter/Bundles/ShortcutDockPlus.bundle`
- daemon：`<bootstrap>/usr/bin/shortcutdockplusd`，launchd label
  `com.shortcutdock.plus.daemon`
- 依赖：`com.opa334.ccsupport`，iOS 15 及以上

## 构建（设备上，Apelin）
`apelin-project.json` 声明 external 构建：

- script `apelin/build.sh`，interpreter `sh`，无参数。

`apelin_project_build` 带着已准备好的 toolchain 和 SDK 运行它
（`APELIN_BOOTSTRAP`、`APELIN_ARCHITECTURE`、`APELIN_PREFIX`、
`APELIN_BUILD_ID`、`APELIN_PACKAGE_DIR`、`APELIN_PROJECT_ROOT`）。脚本：

1. 用 `clang -fobjc-arc` 编译 `ShortcutDockPlus/ShortcutDockPlus.m`：roothide 只编
   `arm64e`，rootless 编 `arm64` + `arm64e` 再用 `lipo` 合；传入
   `-DAPELIN_BUILD_ID="<build id>"` 与 `-DSD_PACKAGE_ID="com.shortcutdock.plus"`；
2. 链接 `-framework Foundation -framework UIKit -framework ControlCenterUIKit
   -framework Preferences -lsqlite3`，用 `-Wl,-undefined,dynamic_lookup`
   （ControlCenter 的类运行期解析，不硬链），`ldid -S` 签名；
3. 编译 daemon（同样按架构），用 `DaemonPlus/ShortcutDockPlusDaemon.entitlements`
   以 `ldid -S<entitlements>` 签名，放进 `usr/bin/`；
4. launchd plist 与 `DEBIAN/postinst`、`DEBIAN/prerm` 由 `@PREFIX@` 替换成
   `$APELIN_PREFIX`（roothide 为空）生成；`DEBIAN/control` 取自仓库的 `control`，
   `Architecture` 按 `APELIN_ARCHITECTURE` 改写；
5. 只往 `$APELIN_PACKAGE_DIR` 写一个 `.deb`（`dpkg-deb --root-owner-group -Zxz`）。

然后 `apelin_package_install` → `apelin_package_confirm_loaded`（目标
`SpringBoard`，`respring: true`）。启动标记行 `ApelinLoaded <build id>`，日志
subsystem `com.shortcutdock.plus`。

## 代码说明
- `ShortcutDockPlus` 是 `NSPrincipalClass`（`CCUIToggleModule` 子类），从
  `-setSelected:` 和自建磁贴内容里的 `UIButton` 两条路径打开面板。
- `SDPRootListController` 是编译进 bundle 的真实 `PSListController` 子类，
  `Info.plist` 的 `CCSPreferencesRootListController` 指向它。`PSListController` /
  `PSSpecifier` 是弱引用声明：控制中心进程没有 Preferences 框架也能加载 bundle。
- 偏好存在 `com.shortcutdock.plus` 域（`ShowNames`、`Haptics`、`ExtraShortcuts`、
  daemon 写的 `KnownShortcuts`），用 `CFPreferencesCopyAppValue` 读；变更发 Darwin
  通知 `com.shortcutdock.plus/changed`。
- 面板是按当前最上层 window 的层号 +100 开的 `UIWindow`，不会被控制中心盖住。
- 快捷指令名字来自只读扫描 `/var/mobile/Library/Shortcuts/Shortcuts.sqlite`
  （daemon 扫，设置页与 SpringBoard 常被沙盒拒绝），并和手动名单合并去重。
- 运行快捷指令走 `shortcuts://run-shortcut?name=<名字>`，先
  `CCUIContentModuleContext -openURL:completionHandler:`，再退 `UIApplication`、
  `LSApplicationWorkspace`。
- `Probe/` 里是 CCSupport 模块提供者（多磁贴）的实验代码，`Probe/.no-provider`
  存在时构建脚本跳过它，当前就是这个状态。

## 发布
apelin_project_build 用 `configuration: release`，每个 bootstrap 各构建一次
（roothide `iphoneos-arm64e`、rootless `iphoneos-arm64`）。
