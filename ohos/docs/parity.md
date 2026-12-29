# 文析助手鸿蒙端功能验收清单

以 [文析助手 2.6.0+260](https://github.com/z7786/wenxi/releases/tag/v2.6.0%2B260) 为功能基线。发布提交是 [a2d9f03](https://github.com/z7786/wenxi/tree/a2d9f036608aab9079f560b9b7a861eaf2c095f5)。核对时，默认分支 [97d6a05](https://github.com/z7786/wenxi/tree/97d6a057c72d9857156a5cbaa6a837b3f47adfe4) 仍为 2.4.5。后续同步需核对标签实际指向的提交。

[第三方鸿蒙版 0.1.3](https://github.com/gudianxingkongmeng/wenxi-OH/releases/tag/v0.1.3-20261223) 作为行为参考。下文关于该版本的判断来自静态分析，未经真机测试。本清单列出待验收行为，不能作为本仓库已实现或已通过测试的证明。

## 当前鸿蒙端范围

本分支面向在线网盘，不提供自建存储和局域网互传。网盘登录使用官方桌面网页，文件管理使用 ArkUI。上游 17 家在线网盘均已接入个人盘原生目录和文件操作。离线测试覆盖接口响应与部分失败分支，真实账号仍需逐家验收。详见[功能表](../README.md)。

- 真机检查可用 `python3 tools/share_smoke.py --device <设备编号>`。脚本会打开应用并输入不含真实分享编号的测试内容，分别点地址和打开按钮，检查系统返回及进程是否重启。
- 用测试账号完成桌面网页登录，确认只在能读取根目录后跳回原生界面。登录二维码只应保存明确识别的登录码。验证相册回读、过期、网页跳转以及多码歧义时的拒绝行为。
- 夸克和 UC 分享分别验证游客、未登录、登录成功、身份切换和无权下载，核查直下未触发转存。受限网络下每个分片都应遵守仅 Wi-Fi 设置。比较相同设备、网络、文件、时间段下的单路与分片实收字节和耗时，校验内容。
- 下文为跨端差异和待验收行为。未完成逐项验收前不能认定已对齐。

## 个人目录接入范围

| 网盘 | 个人盘 | 验收时需要单独检查 |
| --- | --- | --- |
| 夸克、UC | 原生文件操作、下载、创建分享 | 当前账号优先、游客直下、禁止隐式转存 |
| 百度、115 | 原生文件操作，115 还可创建分享 | 百度路径和 115 数字文件编号。下载能力单独核验 |
| 城通、蓝奏云 | 原生文件操作，城通支持取链 | 城通默认空间，蓝奏目录仅能删除空目录、移动仅单文件 |
| 迅雷、PikPak、光鸭 | 原生文件操作及取链 | 登录态、当前设备、验证过期及账号切换 |
| 123、小飞机、蓝奏云优享版 | 原生文件操作及取链 | 翻页、文件和目录同号、取链重定向 |
| 天翼、中国移动 | 原生文件操作及取链 | 系统目录保护、异步任务与部分失败 |
| 中国联通、腾讯微云 | 原生文件操作及取链 | 内容编号与文件编号、父目录、下载授权的有效范围 |
| 阿里云盘 | 原生文件操作及取链 | 资源库和备份盘、设备会话、批量结果 |

“原生文件操作”指目录浏览、新建文件夹、重命名、移动和删除。各家有不同的账号权限和目录限制。只有收到成功回执后才应更新界面。真实账号对照测试需要使用有权限的测试文件。跨盘写入、批量上传和家庭空间应另行验收。

## 网盘覆盖

按上游 [连接器注册表][providers] 和 [分享识别代码][links] 对照。个人目录、分享解析、上传、分享创建、跨盘保存是独立能力。每家都需要用测试账号和自有文件分开验证。

| 平台 | 第三方 HAP 0.1.3 中的线索 | 验收重点 |
| --- | --- | --- |
| 夸克、UC、百度、阿里、迅雷、123、天翼、光鸭、115、蓝奏、小飞机 | 11 家有专门的分享解析分支 | 分别验证有无提取码、过期分享、子目录翻页、取链与实收文件。另测小飞机上传、UC 视频版本选择和夸克快传回退 |
| 中国移动、联通、城通、PikPak | 有个人盘连接器，解析页未见相应分享处理 | 除账号目录外，检查分享能否进入文件列表并下载。移动口令转换后也要继续验证取链 |
| 微云、蓝奏云优享版 | 发现微云连接器，未见独立的优享版连接器 | 上游将两者列为个人网盘。分别测试账号隔离和文件管理 |
| GitHub | 有仓库和 Releases 文件浏览 | 检查分支、标签、文件、附件，区分公开读取和已授权的私有仓库操作 |

## 端到端验收

各行的源码和测试链接指向上游同一提交。测试列用于定位输入与预期结果，ArkTS 工程需在自己的运行环境复验。每项记录构建提交、系统 API、设备、测试数据、期望和实际结果。真实账号、签名文件、授权链接、原始日志不随测试提交。

| 入口与源码 | 验收操作与预期结果 | 上游用例 |
| --- | --- | --- |
| [链接与口令][links] | 通过粘贴、二维码、系统分享和冷启动依次输入多条分享，提取码各自匹配。选择后才开始解析。另测夸克、UC、迅雷、移动口令及无效输入 | [链接][tlinks]、[口令][tcommand] |
| [来源与搜索][search] | 导入、更新、停用及删除自定义规则。并发搜索网盘和磁力，验证网盘排序、包含词、排除词、失效链接、最近搜索。取消后旧结果不得混入新请求 | [搜索][tsearch]、[链接状态][tprobe] |
| [解析通道][parser] | 按网盘切换常规通道和可用的已授权规则，验证超时、缺少配置、撤销授权与回退。不向第三方来源发送网盘账号凭据 | [多网盘规则][tparser] |
| [账号与空间][providers] | 按平台验证登录、重登、退出、同盘双账号、改名、配额、空间切换和家庭云。切换账号后检查下载、收藏和历史仍归属原账号 | [账号身份][taccounts] |
| [文件管理][cloud] | 列表和网格切换，测中文及数字排序、上下级目录、子目录搜索、多选、新建、重命名、移动、删除和批量分享。只给有权限的账号显示操作 | [操作能力][tops]、[批量分享][tbatch] |
| [HTTP 与网盘下载][downloads] | 测 Range、忽略 Range、重定向、直链过期、断网、熄屏与重启。核对并发、限速、移动网络提醒、通知、目录授权、暂停续传和完成动作。逐个比对文件长度和 SHA-256 | [恢复][trecover]、[并发][tconnections] |
| [目录下载][folder] | 下载含同名子文件的嵌套目录，按文件夹显示进度，能展开、暂停、恢复、重启后保留分组。空目录和部分失败需单独记录 | [分组][tfolder] |
| [磁力与 BT][bt]、[ED2K][ed] | 用自有测试内容验证磁力元数据、种子目录勾选、来源状态、边下边播、上传限速、暂停续传、分片校验。单独测 ED2K。复制链接、外部唤起和仅保存种子文件不计作下载完成 | [BT][tbt]、[ED2K][ted] |
| [文件夹上传][uploads] | 多选文件并上传含空目录的目录树，核对进度、已完成跳过、取消、重试、目录重名与权限撤销 | [上传][tupload] |
| [转存与秒传][cross] | 从账号页发起同盘保存、跨盘传输和秒传，统一显示任务。模拟目标已写入但回执丢失，重试不得重复上传。失败或跳过不能计入成功 | [转存][tcross]、[秒传][trapid] |
| [预览][preview] | 离线打开本地图片、文本、PDF、DOCX、表格和 PPTX。大文件、损坏文档和用户取消应有可恢复提示，向外部查看器提交前先确认 | [文档][tpreview] |
| [播放][player] | 本地、网盘、HTTP、HLS 和可边下边播的任务分别验证起播、拖动、倍速、选集、记忆进度、跳片头尾、音轨字幕、截图、睡眠定时、双指缩放、手势和布局 | [播放][tplayer]、[缩放][tzoom] |
| [系统播放][pip]、[投屏][cast] | 切换前后台、媒体控制、画中画、外部播放器。实测 DLNA 发现、投播、暂停、跳转、换集、字幕、音量和断开后本机续播 | [小窗][tpip]、[投屏][tcast] |
| [备份与收藏][backup] | 分类导出、恢复账号、设置、规则、带分类的收藏与背景，覆盖本地和网络存储。验证旧备份、错误密码、无匹配账号及导入失败后原数据完整 | [分类恢复][tbackup]、[收藏][tfav] |
| [外观与交互][theme] | 切换浅深色、实色、玻璃、磨砂和日夜背景。手机、平板、横屏、分屏分别检查字体放大、遮挡、系统返回和重启后偏好 | [外观][ttheme] |
| [启动与诊断][state]、[更新][update] | 模拟损坏配置、离线、公告源不可用、更新失败和可选媒体组件异常。主界面可恢复，更新可取消，导出的诊断信息不含账号凭据 | [恢复][tstartup]、[诊断][tdiag] |

## 容易误判的差异

- 第三方 HAP 的账号页有上传、跨盘转存调用，但传输页仍有未开放提示。需要验证任务能从发起一直走到目标文件确认。
- 其多线程下载会读取全局线程设置，夸克与 UC 上限为 64，百度与阿里为 8，其他默认上限为 16。线程上限、实际连接数与限速分别验证。
- 其解析页将磁力和 ED2K 交给外部应用。批量下载会跳过目录。
- 其截图处理要求本地路径，投屏音量提示到电视端调整。PDF 的 MIME 类型识别不代表应用内可阅读文档。
- 2.6.0 较 2.4.5 增加 FTP、SMB、目录下载分组等功能，还调整了播放缩放、字幕、收藏恢复和夸克快传。详见[上游更新记录][changes]。另有[播放器诊断开发分支][dev]，需单独评估。

## 同步和分发

每次同步记录上游提交，复查连接器、平台代码、测试和[许可范围][license]。上游原创代码及适用移植采用 AGPL-3.0-only。使用 Gopeed 等第三方组件时保留各自的源码、许可和构建材料，核对[第三方说明][notices]。当前使用上游 Android 包名 `com.asterlink.app`。分发前需核对应用标识、签名和更新渠道的归属。

[providers]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/data/cloud_repository.dart
[links]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/domain/links.dart
[search]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/data/resource_search.dart
[parser]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/data/parser_rules/engine.dart
[cloud]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/ui/cloud_page.dart
[downloads]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/download/download_manager.dart
[folder]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/download/download_folder_groups.dart
[bt]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/docs/BT-DOWNLOAD.md
[ed]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/docs/ED2K-DOWNLOAD.md
[uploads]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/upload/upload_folder.dart
[cross]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/docs/CROSS-DRIVE-TRANSFER.md
[preview]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/ui/document_preview.dart
[player]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/playback/playback_controller.dart
[pip]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/playback/playback_pip.dart
[cast]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/playback/cast/dlna.dart
[backup]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/data/classified_backup.dart
[theme]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/ui/app_theme.dart
[state]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/data/state_store.dart
[update]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/lib/data/app_update_service.dart
[changes]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/CHANGELOG.md
[license]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/docs/LICENSING.md
[notices]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/assets/licenses/THIRD_PARTY_NOTICES.md
[tlinks]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/link_parser_test.dart
[tcommand]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/cloud_command_resolver_test.dart
[tsearch]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/resource_search_test.dart
[tprobe]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/resource_link_checks_test.dart
[tparser]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/parser_multicloud_test.dart
[taccounts]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/account_identity_test.dart
[tops]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/cloud_operation_visibility_test.dart
[tbatch]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/batch_share_test.dart
[trecover]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/download_recovery_test.dart
[tconnections]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/download_connections_test.dart
[tfolder]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/download_folder_groups_test.dart
[tbt]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/torrent_playback_test.dart
[ted]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/ed2k_test.dart
[tupload]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/upload_folder_test.dart
[tcross]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/share_transfer_test.dart
[trapid]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/rapid_transfer_manager_test.dart
[tpreview]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/document_preview_widget_test.dart
[tplayer]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/playback_features_test.dart
[tzoom]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/player_pinch_zoom_test.dart
[tpip]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/playback_small_window_test.dart
[tcast]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/cast_control_test.dart
[tbackup]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/classified_backup_test.dart
[tfav]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/cloud_favorites_restore_widget_test.dart
[ttheme]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/appearance_test.dart
[tstartup]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/startup_recovery_widget_test.dart
[tdiag]: https://github.com/z7786/wenxi/blob/a2d9f036608aab9079f560b9b7a861eaf2c095f5/test/diagnostics_test.dart
[dev]: https://github.com/z7786/wenxi/compare/a2d9f036608aab9079f560b9b7a861eaf2c095f5...a231b6ec2f2fe984e85491ea759da1851ceb9e08
