# 影调即传 (YingDiao JiChuan / Z Transfer)

尼康 / 索尼相机照片传输与影调（LUT）应用，iOS + Android。由 **bo&Evelyn** 制作。

> 目标：让这个软件活下去，被更多摄影师使用、一起维护、适配更多机型。
> 一个人的力量有限，欢迎 issue、PR 和真机测试反馈。

<!-- 截图占位：发布前放入 docs/screenshots/ 并取消注释
![连接页](docs/screenshots/connect.png)
![照片页](docs/screenshots/photos.png)
![云创](docs/screenshots/recipes.png)
![边拍边传](docs/screenshots/tether.png)
-->

## 功能

- **连接**：尼康 Z 全系、索尼微单全系；有线（USB PTP）+ 无线（PTP/IP）；
  索尼新机型访问认证走 SSH 隧道，多台机器钥匙自动记住、换机自动识别，
  不需要钥匙的机型不弹输入框。尼康与索尼逻辑严格隔离，互不影响。
- **照片**：最近 / 其次 / 全部日期分组，扫描中可先选先传；滑动批量选择
  （横滑连选、竖滑滚动，仿系统相册）、全部导入、删除机内照片（强确认）、
  重复导入提示、单进度条。
- **边拍边传**：默认关闭，手动开启才传；索尼 FTP 边拍（相机直推）、
  尼康/索尼 PTP 边拍；不自动导入旧照片。
- **云创**：内置影调配方库（参数化复刻，非官方 LUT/NP3 文件），点选预览、
  调强度、批量套 LUT 导出全部、视频套 LUT。无需下载/管理 LUT 文件。
- **说明书**：应用内右上角说明书，复杂操作配图讲解；界面简约、少字。

实测速度参考（真机）：索尼 A7M5 无线约 17 MB/s；尼康 Z6 II 有线约 30 MB/s、
无线约 1.7 MB/s（2.4GHz 硬件上限）。

## 安装

### iOS
1. 用 Xcode 打开 `ios/ZTransfer.xcodeproj`。
2. 选择自己的 Personal Team，Bundle ID 改成自己的（如 `com.yourname.ztransfer`）。
3. 连接 iPhone/iPad，Run。免费 Apple ID 签名 7 天需重签（数据保留）；
   也可导出 IPA 用爱思助手等工具签名安装。
4. 要求 iOS 17+，通用（iPhone + iPad）。

### Android / 鸿蒙
```sh
cd android
./gradlew assembleRelease   # 或 assembleDebug
```
- 要求 Android 8.0+（minSdk 26）。
- Release 签名：自备 keystore，通过环境变量提供（仓库不含任何密钥）：
  `ZT_KEYSTORE`、`ZT_KEYSTORE_PASSWORD`、`ZT_KEY_ALIAS`、`ZT_KEY_PASSWORD`。
  未设置时请用 debug 构建或自行配置签名。

## 使用要点

- 无线：相机开 Wi-Fi 热点 → 手机/平板在系统设置加入热点 → 应用内选品牌连接。
  索尼 A7M5 等访问认证固定开启的机型，首次需填用户名/密码/指纹
  （相机 MENU → 网络 → 网络选项 → 访问身份验证信息；支持拍照识别），之后自动记住。
  老机型关掉访问认证可直连，不用填。
- 有线：数据线连接，插线自动连接；浏览旧照片用影像传输/MTP，
  边拍用 PC 远程（索尼）。
- 索尼 FTP 边拍：相机与平板连同一路由器/手机热点，应用内开 FTP 开关，
  按说明书填服务器地址/端口/账号，相机开自动 FTP。
- 删除机内照片不可恢复，应用会二次确认；请先确认已导入。

## 仓库结构

```
ios/       Swift / SwiftUI（无第三方依赖）
android/   Kotlin（Gradle）
docs/      截图与文档
```

## 参与贡献

见 [CONTRIBUTING.md](CONTRIBUTING.md)。最需要的帮助：
新机型真机测试（附应用内诊断日志）、协议适配、手机/平板布局优化。

## 素材与署名

- 连接页相机机身照片来自 Wikimedia Commons 各摄影者
  （CC BY / CC BY-SA / CC0），已缩放裁切，详见 [ATTRIBUTION.md](ATTRIBUTION.md)。
- 应用图标（s&n 素描）与示例照片版权归作者，未经许可请勿单独商用；
  代码按 MIT 许可（见 LICENSE）。
- Nikon、Sony 等商标归各自权利人；本项目与尼康/索尼无隶属关系。
- 云创配方为参数化近似复刻，不是尼康官方云创/NP3 文件。

## 许可

MIT。见 [LICENSE](LICENSE)。
