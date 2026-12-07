<img src="./Assets/AppIcon.png" width="96" height="96" alt="Touch Bar 亮度助手图标">

# Touch Bar 亮度助手

如果你的 MacBook Pro 在触控栏变暗时闪白，可以用这个菜单栏工具找出面板能稳定显示的最低亮度。保存下限后，助手会控制亮屏亮度，并在闲置约 50 秒时让 Touch Bar 直接熄灭，跳过息屏前的渐暗过程。

## 安装

1. 在 [GitHub Releases](https://github.com/zhaor1995/TouchBarDirectSleep/releases/latest) 的 **Assets** 中下载 `TouchBarDirectSleep-版本号.zip`。
2. 完整解压 ZIP，双击 `Install.command`。安装器优先使用访达的“应用程序”文件夹（`/Applications`）。该位置不可写或同名应用由其他用户管理时，会安装到个人“应用程序”文件夹（`~/Applications`）。安装完成后可在启动台搜索“Touch Bar 亮度助手”，也可从菜单栏打开。已有版本可直接升级，亮度下限会保留。

发布包采用本地签名，尚未经过 Apple 公证。如果 macOS 提示无法验证开发者，请确认文件来源后参照 [Apple 的开启说明](https://support.apple.com/zh-cn/102445)。

## 校准亮度

1. 点菜单栏中的助手图标，选择“校准亮度…”。
2. 从稳定的亮度开始，慢慢往左拖动滑块。每档观察实体 Touch Bar 几秒。如果看到白闪，用 **＋** 每次调高 1 尼特，找出能重复保持稳定的值。
3. 点“保存下限”。助手会接管触控栏的亮度，保留已高于下限的亮度，限制之后的调低请求。再次打开面板校准时可以临时低于下限，点“取消”即可恢复。
4. 保持电脑开盖，静置约 80 秒，观察触控栏息屏前是否还闪。轻碰触控板确认能正常唤亮。

退出助手会恢复原来的自动或手动亮度模式。若要移除应用、登录启动项和校准设置，双击安装包中的 `Uninstall.command`。

## 开盖后触控栏不亮

如果触摸有反应，面板却一直是黑的，可在菜单栏选择“恢复黑屏的触控栏…”。点击“恢复显示”后，内建和外接屏幕会短暂熄灭，工具会在约 5 秒后请求唤醒。按系统设置，你可能需要解锁。

助手会核对触控栏的实际供电状态。面板断电时，驱动可能仍返回最低亮度读数；此时校准面板显示“—”。若助手直接息屏后多次唤亮失败，本次运行会暂停直接息屏，保留已保存的亮度下限。

## 兼容性

| 机型 | 验证情况 |
| --- | --- |
| 13 英寸 MacBook Pro，M1，2020 年 | 已在 macOS 15.5 上实测亮度校准和直接息屏 |
| 13 英寸 MacBook Pro，M2，2022 年 | 支持试用，尚待实机验证 |

每块面板的稳定亮度都可能不同。这个方法用于低亮度触发的闪烁，其他原因造成的闪烁仍可能出现。程序使用 macOS 的非公开 Touch Bar 接口，系统升级可能影响兼容性。

## 从源码构建

在装有 Xcode 命令行工具的 Mac 上运行以下命令。

```sh
git clone https://github.com/zhaor1995/TouchBarDirectSleep.git
cd TouchBarDirectSleep
./build.command
```

脚本会编译应用、生成图标并打包，将 `TouchBarDirectSleep-版本号.zip` 写到仓库的上一级目录。

## 许可证

[MIT License](./LICENSE)
