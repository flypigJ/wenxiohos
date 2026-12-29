# 鸿蒙端第三方资源

## 应用图标

应用与入口使用 [上游 Android 启动图标](../../android/app/src/main/res/drawable-nodpi/app_icon_legacy.png)。运行 `python3 tools/providers.py` 可将其原样同步到 [AppScope](../AppScope/resources/base/media/icon.png)。`--check` 会同时核对应用图标和下方的服务图标。

## 网盘图标

上游 `assets/icons` 和 `lib/domain/models.dart` 中的网盘图标及映射通过 `tools/providers.py` 同步到鸿蒙模块。两种蓝奏云共用上游的 `lanzous.png`。图标只用于标识对应服务。执行 `python3 tools/providers.py --check` 可以离线核对资源内容。

## 文件图标

文件类型映射、`ic_light_*.svg` 以及用作文件夹标识的 `taildrive_folder_*.png` 来自 MeshArc。来源和 BSD-3-Clause 许可随包保存在 `entry/src/main/resources/rawfile` 中。

## 阿里云盘设备会话

`entry/src/main/ets/cloud/drives/vendor/secp256k1.js` 是 npm 包 [@noble/secp256k1 3.3.0](https://www.npmjs.com/package/@noble/secp256k1/v/3.3.0) 的原始 `index.js`。MIT 版权声明随 HAP 保存在 `entry/src/main/resources/rawfile/noble-secp256k1-LICENSE.txt`。同目录的声明文件只声明本项目使用的接口。HMAC、SHA-256 和随机数由 HarmonyOS CryptoArchitectureKit 提供。

- npm 发布包的 SHA-512 完整性为 `sha512-CK4x4wbZ69I1EoRMb4gtKlRXUwcRliCyuXfdwv93zcj8a9Ghn0JO+Ro8DB8GF+b4wh8wQE7rD6/BMqSxg15VWQ==`。
- JS 文件的 SHA-256 为 `3c634f12acf108c6b11b9501083bb9dbd0eeafdd9855c9a1106d48e37eba3372`。离线测试校验源文件摘要和合成消息签名，升级时需要同步更新摘要并检查声明、许可证和真机兼容性。
- 设备名使用应用随机生成的本地安装标识。会话密钥在内存生成并在签名后清零。请求只向对应的阿里云盘接口提交公钥、会话签名与当前会话信息。
