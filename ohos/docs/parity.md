# 文析助手鸿蒙端功能验收清单

以 [文析助手 2.6.0+260](https://github.com/z7786/wenxi/releases/tag/v2.6.0%2B260) 为功能基线。发布提交是 [a2d9f03](https://github.com/z7786/wenxi/tree/a2d9f036608aab9079f560b9b7a861eaf2c095f5)。核对时，默认分支 [97d6a05](https://github.com/z7786/wenxi/tree/97d6a057c72d9857156a5cbaa6a837b3f47adfe4) 仍为 2.4.5。后续同步需核对标签实际指向的提交。

[第三方鸿蒙版 0.1.3](https://github.com/gudianxingkongmeng/wenxi-OH/releases/tag/v0.1.3-20261223) 作为行为参考。下文关于该版本的判断来自静态分析，未经真机测试。本清单列出待验收行为，不能作为本仓库已实现或已通过测试的证明。

## 当前鸿蒙端范围

本分支面向在线网盘，不提供自建存储和局域网互传。网盘登录使用官方桌面网页，文件管理使用 ArkUI。上游 17 家在线网盘均已接入个人盘原生目录和文件操作。离线测试覆盖接口响应与部分失败分支，真实账号仍需逐家验收。详见[功能表](../README.md)。

- 真机检查可用 `python3 tools/share_smoke.py --device <设备编号>`。脚本会打开应用并输入不含真实分享编号的测试内容，在同一进程内先后打开夸克和 UC 测试卡片，分别点击地址和标题，检查卡片是否刷新、目录标题、系统返回及进程是否重启。
- 用测试账号完成桌面网页登录，确认只在能读取根目录后跳回原生界面。登录二维码只应保存明确识别的登录码。验证相册回读、过期、网页跳转以及多码歧义时的拒绝行为。同一份凭据连续三次明确失效后停止自动请求，换凭据或主动重试可恢复。网络超时可点“重新验证”，也可等待自动重试。验证期间关闭页面不应切换账号。退出或切换账号后马上打开另一网盘，原网盘的结果不应覆盖当前网盘的状态或容量。
- 切换列表和网格、滚动离屏、在子目录搜索时检查夸克和 UC 缩略图。仅允许向已验证的官方接口首跳发送对应账号凭据。空白、超限和不可信来源回退到文件图标。换号后旧图片不得在新账号出现。
- 网盘播放或预览地址过期时点重试，核对原账号、文件身份、权限和版本。播放重试应回到此前的播放时间，来源已变更时停止。
- 夸克和 UC 分享分别验证游客、未登录、登录成功、身份切换和无权下载，核查直下未触发转存。单个文件缺少凭据、凭据失效或成功响应含空列表时，只在原账号和原目录尝试一次刷新。文件权限被拒绝、版本变化或多条结果应停止。受限网络下每个分片都应遵守仅 Wi-Fi 设置。比较相同设备、网络、文件、时间段下的单路与分片实收字节和耗时，校验内容。
- 下文为跨端差异和待验收行为。未完成逐项验收前不能认定已对齐。

## 网盘覆盖表

下表列出当前连接器已实现的请求路径，未使用真实账号逐项验收。所有平台均可原生浏览个人目录、创建文件夹、重命名、移动、删除并申请下载，也都接入了分享目录。下载和编辑仍取决于文件权限，某些公开链接只能在官网操作。

| 网盘 | 分享文件直下 | 上传到个人盘 | 限时分享 | 需单独验证 |
| --- | --- | --- | --- | --- |
| 夸克、UC | 支持 | 支持 | 支持 | 游客和登录直下，批量转存，任务内部编号与对外链接编号可能不同 |
| 百度 | 目录直链、分享授权或本人原件 | 支持 | 支持 | 个人盘路径和分享文件编号、验证码、登录失效后回到原来的文件 |
| 115 | 支持 | 支持 | 支持 | 数字编号、批量转存、网页上传表单和回执 |
| 阿里 | 仅目录明确下发原件链接时 | 支持 | 支持 | 资源库和备份盘写入范围、设备会话、禁止把预览地址当成原件 |
| 123 | 仅目录明确下发原件链接时 | 支持 | 支持 | 上传仅用官方签发的分片地址，文件与目录同号、分页和取链 |
| 迅雷 | 仅重新读取分享目录拿到原件时 | 支持 | 支持 | 分享票据、当前设备、登录过期和账号切换 |
| 光鸭 | 支持 | 支持 | 支持 | 存储授权、对象及分片回执 |
| 小飞机 | 仅服务端提供可用 HTTPS 原件时 | 支持 | 最多 5 项 | 重新核验分享文件与提取码，游客与登录路径 |
| 天翼 | 网页通道允许的文件大小范围内 | 支持 | 1 或 7 天，自动发码 | 家庭空间只读、系统目录保护与异步任务结果 |
| 移动 | 无独立取链接口 | 支持 | 自动发码 | 完整分享标识、个人和只读家庭空间区分 |
| 联通 | 支持 | 支持 | 未接入 | 带分享编号的完整链接、嵌套目录、只读家庭空间 |
| 城通 | 支持 | 支持 | 仅账号默认设置 | 只在当前账号可写的默认工作区上传 |
| 蓝奏云 | 支持 | 支持 | 仅原有长期链接 | 公开分享目录、单文件移动、空目录删除、官网提供的近似文件大小 |
| PikPak | 仅目录明确下发原件链接时 | 支持 | 支持 | 不能自动转存来代替直下，校验服务端回执 |
| 蓝奏云优享版、微云 | 仅目录明确下发原件链接时 | 支持 | 未接入 | 上游以个人盘为主，额外的公开目录适配仍需验证 |

- 夸克、UC、115、百度、阿里、123、小飞机、天翼、移动、迅雷、PikPak 和光鸭支持手动转存普通分享。选中项目并确认目标后，应用从根目录逐层核对来源、权限及目标重名。收到回执后重新读取目标目录，逐项核对文件名、类型、可用的精确大小和目标编号。未确认结果时不自动重发。下载和预览不会触发转存。
- 百度分享缺少目录直链和分享签名时，只有在当前账号身份与分享者相符、文件编号和原路径均经个人盘确认后才能从本人原件取件。不会将其他人的分享编号用作个人盘编号。测试时还应验证取消、换号、权限拒绝、路径变化和文件名重复的情况。
- 百度的非根目标同时核对路径和文件夹编号。转存本人的分享时走个人盘复制。测试时分别验证受限分享、登录中途换号、同名目录被替换、部分文件失败和目录索引延迟。
- 阿里云盘普通分享和快传分别识别。快传匿名读取预览，用户确认后复核同一快传，再向所选个人空间整包转存。预览可能不完整，包名和预览条数不能用于判断重名或成功数量。按服务端返回的全部目标编号与前后目录核对，部分完成、回执缺失或账号变更均不重发。
- 从已绑定账号的个人盘长按“复制到”，可选择另一家网盘，或同一网盘里经过身份核验的另一个账号。目标列表按网盘和账号备注区分，不切换当前账号。每次最多 500 项，可包含文件夹和有精确大小的非空文件。需能通过 HTTPS 核验原件，不支持播放清单。
- 同盘跨账号要求双方有可重验且不同的服务端用户标识。迅雷和移动暂不支持。测试时覆盖账号同名、目标账号未选中、切换或退出、目录恢复后账号失效等情况。检查城通目标空间的本人归属及写入权限，阿里云盘的相册目录、备份盘和资源库应按账号分别重验。
- 复制单个文件夹时，先遍历来源并核对所有文件的目标大小限制。每棵树最多 40 层、3,000 个文件和 10,000 个文件夹。保留空目录，合并名称完全相同且唯一的文件夹，跳过其中已有的同名文件并报告数量。单独选中的文件重名时停止。重试先核验源目录、目标路径和已完成文件的回执。测试时分别模拟目标目录被替换、第一项成功后取消、第二项提交后断网、快速切换账号。
- 目标为 123、光鸭或天翼时，复核个人盘来源后可用原件摘要尝试秒传。只允许来源提供的完整 MD5，排除夸克文件标识、百度普通 md5、未知格式和预览地址。命中后复查目标目录的名称、编号、大小和摘要，再显示“已秒传”。没有可信摘要、目标不支持或服务端明确未命中时，先下载到临时缓存再经上传队列写入。没有独立的秒传口令导入入口。
- 复制时核对两端账号、源文件身份和大小、目标重名与服务端回执。受“仅 Wi-Fi”设置约束，暂停或转后台后重新发起取件，不会删除来源。进程异常退出后在下次启动时只清理应用自己的复制缓存。测试时要分别检查传输中切换账号、目标写入后掉线、回执不一致和本机空间不足。
- 城通单次选择一个文件或文件夹，使用当前账号的默认提取码和有效期设置，可能不需要提取码。只允许在已核实的本人可写空间创建，提交前重新核对空间和父目录。蓝奏云单次复制一个现有长期链接，只有明确开启“更改提取码”才会为原链接设置 2 至 12 位字母或数字，写入后复读核对。两者均不提供限时选项。剪贴板复制失败时只重试复制，不重新提交。检查链接重新粘贴后是否正确识别平台与提取码。
- 个人盘限时分享默认 7 天。除表中注明外可选 1、7、30 天，自定义四位字母数字提取码，最多 100 项，服务端限制优先。
- 下拉刷新时立刻返回或进入另一个目录，旧响应不能覆盖新目录。百度同一路径替换文件后，旧搜索结果和旧菜单不能操作新文件。123 网盘文件和目录编号相同时，两项都要可查。首页扫码和粘贴晚于新输入或切换页面返回时，保留用户最新的选择。
- 在资源搜索点按系统粘贴按钮，验证只有可识别的公开规则进入待选列表，其他剪贴板内容不回显。首次选择来源时，“仅启用”不发送关键词，“启用并搜索”只向所选来源查询，保存过程中退出不应触发后台查询。
- 搜索默认不会访问单个结果。启用本次检测后，限百度、123、天翼和迅雷的公开分享，每批最多 15 条，使用固定的 HTTPS 请求路径，不发送登录信息和提取码。验证码、限流、重定向和未知结果不能标记成失效。确认滚动过程中已发布结果不重排。
- 文件名按拼音和数字自然排序，目录优先。核对全角数字、繁简体、中文集数、前导零和超长编号。多音字以系统词库为准。时间排序时缺少日期的项目置后，按所选方向比较名称。时间或大小相同时保留原顺序。
- “我的”中的“背景与材质”使用系统图库单选本机图片，输入最多 32 MiB，长宽比不超过 12∶1。应用按方向校正，将长边限制在 2560 像素以内，保存不带原始 EXIF 的私有 JPEG。检查切换深浅色、解码失败、取消更换、保存失败和重启。原图不变，导出收藏不含背景。检查宽度达到 720 vp 时切换至宽屏构图、侧栏及双栏解析页。
- 网盘页支持长按拖拽排序，点击调整按钮亦可上下移动。隐藏仅影响首页列表，账号管理仍显示全部网盘。检查修改后取消、保存、恢复默认，以及重启后的显示顺序。
- 上传文件选择上限 500 个。目录树最多 10000 项、64 层，单次只选一个目录。115 单个文件最大 5 GiB，API 26 以下的 115 和蓝奏云表单限制为 16 MiB。网盘的单文件限制、配额和接口返回的分片数也会影响能否上传。验证时覆盖提交后断线、取消、重名、账号切换和错误回执。
- 每个平台分别验收非空文件、文件夹、跨盘复制、重名、取消、过期和上传后的目录核对。验证微云的临时上传授权、联通分区切换、天翼分片摘要、迅雷及 PikPak 的账户权限。微云上传主机不会收到主站 Cookie，服务端若要求这类凭据则停止上传。服务器可能保留未完成的临时分片。
- 账号切换不会将个人盘任务重新绑定到其他账号。能核验本人标识时可在过期后关联原来的文件收藏和备注。移动、迅雷及其他无法确认本人标识的旧会话保持隔离，不能只凭昵称认定同一人。

## 下载条件

- 单文件并发上限可按网盘设置，支持沿用全局设置、自动和手动上限。设置变更对新任务生效。自动并发按实时网络能力选择。非计费 Wi-Fi 且无 VPN 或应用网络绑定冲突时，夸克和 UC 上限 512 路，123、光鸭、移动、天翼、微云、联通和蓝奏云优享版上限 64 路。其他网络分别降至 64 和 16 路。115 上限 16 路，阿里、百度、城通、GitHub、迅雷、PikPak 和小飞机上限 8 路。与[上游夸克连接数实测](../../docs/QUARK-DOWNLOAD-CONNECTIONS.md)使用的桌面内核、硬件和网络不同，不能按并发上限推算手机速度。
- 对应前台分片路径要求 HTTPS、未限速、已知长度至少 16 MiB、服务器支持字节范围并具备可核对的文件版本。请求池总并发不超过 512，响应缓冲预算 64 MiB。自动任务回到非计费 Wi-Fi 后逐步恢复并发。有断点的任务保留分片布局，应用重启只恢复已校验的区间。旧版明确使用默认值且尚未接收文件数据的任务可以重新计算并发。手动指定的上限保持不变。活跃数统计在途请求，不能当作实际 TCP 连接数。
- 检查夸克、UC 的数字字符串大小、目录缺失大小但取链返回准确长度、重复文件编号和大小冲突。个人盘 UC 取链时比对可用的原件摘要。百度个人盘目录缺失长度时须核验路径、文件编号和类型，再使用元数据中的准确值。进度停滞两秒后旧速度应清零。
- 已登录且可确认文件身份的任务和符合条件的匿名分享，在本次进程内收到 HTTP 401、403、410 时可重新申请下载地址。每次启动下载最多尝试两次。分片已写入时须核对同一强 ETag、精确总长和每个区间。换地址后即使 ETag 和总长相同也从头下载。版本或总长冲突时不回退到无条件单路下载。系统接管的单流任务只替换明确失败且没有接收数据的任务。失效的原地址不会在重启后自动重试，需重新解析。
- 前台请求池的音视频任务在收到已校验的分片后，可直接点卡片边下边播。原生播放器只读队列已写入的连续区间。拖到未下载的位置时，在该任务原有并发上限内优先调度所需分片，等待超时后可以重试。下载完成改名后继续读取，暂停下载、换账号、删除任务或原件版本变化后停止读取。检查跳到视频尾部、连续拖动、返回、切换网络和结束发布时的完整性。系统单流、后台分片和播放清单不走该入口。
- 目录下载先检查树的深度与数量，超限不提交。停止添加时应中止目录分页，已加入的任务保留。组内区分已完成、失败、已移除和未加入，空目录随组保留。完成后长按组标题，选择本机目标目录导出。删除组内部分文件后只导出剩余文件。检查同名目录、新增后缀、不同子目录同名文件、取消、磁盘空间和权限失效。导出时最多需要单个文件的额外缓存空间，已导出的文件保留。纯空目录不会建立下载任务，旧版分组可逐文件导出。
- 验收应区分未开始、正在下载、暂停、已完成、失效和服务器限流。记录任务收到的字节数、耗时和完整文件摘要，不能将临时文件的预分配大小计为进度。
- 个人盘、分享目录和下载队列的授权范围分别检查。失效时保留可用的断点，拒绝在另一个账号下继续使用原账号的授权。

## 第三方鸿蒙版参考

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
