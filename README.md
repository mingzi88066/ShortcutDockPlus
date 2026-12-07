# 快捷指令面板 Plus（Shortcut Dock Plus）

控制中心里的「快捷指令面板」——点一下磁贴，弹出一张面板，网格列出你所有的快捷指令，点哪个就跑哪个。

- 形态：**越狱插件**（CCSupport 的 Control Center bundle），roothide / rootless
- 包名：`com.shortcutdock.plus`，版本 1.4.4
- 依赖：`com.opa334.ccsupport`，iOS 15 及以上
- 产物：`.deb`（Sileo / Zebra / Irisin 安装）

## 装了什么

| 路径 | 内容 |
| --- | --- |
| `/Library/ControlCenter/Bundles/ShortcutDockPlus.bundle` | 模块本体、`Info.plist`、图标、设置页 `Root.plist` |
| `/usr/bin/shortcutdockplusd` | 读快捷指令数据库、缓存名字的 daemon |
| `/Library/LaunchDaemons/com.shortcutdock.plus.daemon.plist` | 拉起 daemon 的 launchd 任务 |

偏好域 `com.shortcutdock.plus`，与旧版 `com.shortcutdock.cc` 互不影响，两个包可以同时装。

## 这个版本做了什么

最初的做法是用 `presentViewController:` 弹面板。控制中心本身就是一张 cover sheet，从非第一方 bundle 往它上面 present，在 iOS 16/17 上经常**静默失败**：不报错、不崩溃，就是没反应。

后来又发现第二个坑：面板放在 `windowLevel = 100000` 的自建 window 里，而控制中心自己的 window 层远高于这个值 —— 面板其实弹出来了，只是被控制中心盖住，看起来就是「点了没反应」。

现在：

1. **面板按当前最上层 window 的层号 + 100 开窗**。控制中心打开时最上层的 window 属于控制中心，面板就在它上面；控制中心收起时就在主屏上。
2. **磁贴有两条点击路径**：`CCUIToggleModule -setSelected:` 回调，以及磁贴内容里一个真实的 `UIButton`。任一条通就能开面板。
3. 共享的数据库读不到时不再「空面板」：设置页里有**手动名单**，一行一个快捷指令名字，面板会把它和 daemon 读到的名字合并去重。

## 安装

1. 越狱环境（RootHide / Dopamine 等）并已装 CCSupport
2. 用包管理器安装 `com.shortcutdock.plus` 的 deb（装完自动拉起 daemon；模块随 respring 生效）
3. 设置 → 控制中心 → **移除旧的「快捷指令面板」再重新添加**
4. 点磁贴

## 设置页

设置 → 控制中心 → 「快捷指令面板 Plus」右侧 `>`：

- **显示快捷指令名称**：面板里气泡下面要不要显示名字
- **点按震动反馈**
- **快捷指令名字**：手动名单，一行一个（逗号也行）。名字要和「快捷指令」App 里显示的一致
- **预览面板**：不离开设置就能看面板长什么样
- 重新读取 / 打开「快捷指令」App

## 原理

- **列表**：`shortcutdockplusd` 只读打开 `/var/mobile/Library/Shortcuts/Shortcuts.sqlite`，先找 `*SHORTCUT*` 表、再退到 `*WORKFLOW*` 表，只认有 `ZNAME` 列的表；有 `ZTOMBSTONE` 列时过滤已删除项，路径不存在时再扫 AppGroup 容器。结果写进偏好域 `KnownShortcuts`；设置页的手动名单是补充，两者按名字合并去重。
- **运行**：`shortcuts://run-shortcut?name=<名字>`，优先 `CCUIContentModuleContext -openURL:completionHandler:`（顺带收起控制中心），失败退到 `UIApplication`，再退到 `LSApplicationWorkspace`。
- **面板**：自建 `UIWindow`，层号取当前拥有最上层 window 的 scene 的最高层 + 100，关闭时把 window 隐藏并释放。
- **设置页**：`SDPRootListController` 是**编译进 bundle 的真实 `PSListController` 子类**（`Info.plist` 的 `CCSPreferencesRootListController` 指着它），CCSupport 在设置进程里 `[bundle load]` 之后按名字就能拿到。`PSListController`/`PSSpecifier` 的声明是**弱引用**：控制中心进程里就算没有 Preferences 框架，bundle 照样能加载。

## 排错

```sh
oslog | grep ShortcutDockPlus
```

| 日志 | 含义 |
| --- | --- |
| 没有 `ApelinLoaded` / `bundle loaded` | bundle 没被 SpringBoard 加载，检查 CCSupport 和安装路径 |
| 有 `bundle loaded`，无 `tile controller ready` | 模块实例没创建，`NSPrincipalClass` 没对上 |
| 点磁贴无 `toggle callback` 也无 `tile button tapped` | 触摸完全没到我们这里，磁贴被 CC 容器接管 |
| 有 `panel in private window` 但看不到面板 | windowLevel 不够或被系统 window 遮住 |
| 面板出现但为空 | daemon 没读到数据库，`shortcutdockplusd --once` 看日志，或直接在设置页填名字 |

## 构建

在设备上（Apelin）：`apelin/build.sh` 是 external 构建脚本，`apelin-project.json` 指向它。`apelin_project_build` 用设备上的 toolchain 编 `arm64e`（roothide）或 `arm64 + arm64e`（rootless），`ldid -S` 签名，装到上面那张表的路径，只往 `$APELIN_PACKAGE_DIR` 写一个 `.deb`。细节见 `AGENTS.md`。

## 仓库

https://github.com/mingzi88066/ShortcutDockPlus
