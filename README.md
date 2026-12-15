# 影调即传 (YingDiao JiChuan / Z Transfer)

尼康 / 索尼相机照片传输与影调（LUT）应用，iOS + Android。由 **bo&Evelyn** 制作。

> 目标：让这个软件活下去，被更多摄影师使用、一起维护、适配更多机型。
> 一个人的力量有限，欢迎 issue、PR 和真机测试反馈。

## 功能

- **连接**：尼康 Z 全系、索尼微单全系；有线（USB PTP）+ 无线（PTP/IP）；索尼新机型访问认证走 SSH 隧道，多台机器钥匙自动记住。尼康与索尼逻辑严格隔离。
- **照片**：最近 / 其次 / 全部日期分组；滑动批量选择、全部导入、删除机内照片、重复导入提示。
- **边拍边传**：默认关闭，手动开启才传；索尼 FTP 边拍、尼康/索尼 PTP 边拍。
- **云创**：内置影调配方库（参数化复刻，非官方 LUT/NP3），批量套 LUT 导出、视频套 LUT。
- **说明书**：应用内右上角说明书，复杂操作配图讲解。

实测速度：索尼 A7M5 无线约 17 MB/s；尼康 Z6 II 有线约 30 MB/s、无线约 1.7 MB/s。

## 安装

### iOS
1. Xcode 打开根目录 `ZTransfer.xcodeproj`
2. 选自己的 Personal Team，Bundle ID 改成自己的
3. 连接 iPhone/iPad，Run。免费签名 7 天重签。要求 iOS 17+

### Android / 鸿蒙
cd android 后 ./gradlew assembleRelease，要求 Android 8.0+，签名自备 keystore。

## 许可
MIT。机身照片来自 Wikimedia Commons，署名见 ATTRIBUTION.md。
