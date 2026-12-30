# SDK 更新记录

## 2.1.15 (Adjust 归因结果自动同步)

**重要：不兼容变更** Web 默认读取已初始化的 Adjust 归因和 Web UUID。四端默认识别可用的交接码，支持归因晚到时补齐。原有明确的拒绝设置仍生效，升级前检查应用授权和路由。登录后异步同步实际返回的渠道、系列、广告组、创意、跟踪链接、点击标签及成本，跳过冲突数据。保留原业务回调，不上传原始回调，不重写历史事件。先升级中台归因接口。回退可锁定 2.1.14，已写入的属性不回退。Windows 环境未验证 iOS 编译及真实商店安装回调。

## 2.1.14 (APP Adjust ADID)

**重要：不兼容变更** 2.1.14 起 Android、iOS、Flutter 原生端 MpClient 的 monitoringConsent 默认从 false 改为 true。先初始化项目自己的 Adjust SDK。使用已有登录态或新登录后自动尝试读取 Adjust ADID 并同步。Web 不变。升级前检查应用隐私设置，未获所需许可或用户拒绝时显式传 false。运行中撤回时在退出前调用 bindAdjustAdid(null)，Swift 传 nil，后续初始化传 false。开关不会弹窗或取得用户授权。中台已有接口无需部署。验证登录后 monitoring/native 返回 registered=true，关闭时不自动读取或上传。回退到 2.1.13 仅恢复旧默认值，已同步数据不会自动撤回。iOS 编译及真机联调未在 Windows 验证。

## 2.1.13 (Adjust 自动接入)

新增可选的一次性绑定，保留 2.1.12 手动转发接口。Web 生成承接链接时附带允许的广告维度。原生端接收直达与延迟链接，按 APP 和目标校验，登录后通知业务。无需改数据库或重新部署中台。旧项目需按各端说明绑定，不能同时启动两套登录。回退时移除新入口并锁定 2.1.12。Windows 上未验证 iOS 构建及 Adjust 真机安装回调。

## 2.1.12 (2026-12-24)

Web 增加显式配置的 Adjust 承接链接生成和解析。Android、iOS、Flutter 可接收宿主转发的直达或延迟链接，校验目标和 APP 后复用延迟承接。仅对受信任的自有 Adjust 链接启用，嵌套链接中的游客承接码会经过链接服务商，禁止记录或公开分享。

## 2.1.11 (2026-12-23)

四端 MpClient 增加 monitoringConsent，允许监测后自动读取 Adjust 标识并在登录后同步，保留手动绑定。配套中台支持续订继承原订单的待补齐设备关联。

## 2.1.10 Web

启用自动广告归因后默认优先使用入口链接渠道，自动 page_view 去除查询串和片段，不再读取未绑定账号的旧归因缓存。可用 preferEntryChannel: false 恢复旧行为。

## 2.1.9 Flutter

同步公开标签 v2.1.9。新增 MpTracker.debugHttpClient 和 MpClient.post，支持共享外部 HTTP 客户端、无请求体 POST 与可选空 data。

## 2.1.9 Web

新增点击标识识别、渠道别名、首次访客等待和账号归因重试。接入与迁移见 Web README。原生端保持 2.1.8。

## 2.1.8 (2026-12-22)

Android、iOS 和 Flutter 原生端增加 bindAdjustAdid。取得授权后绑定 Adjust 读取方法，登录后异步同步并重试，支持延迟补齐订单。传 null 解除绑定。

## 2.1.7 (2026-12-22)

- Android、iOS、Flutter 原生支持延迟承接、两秒启动等待和账号变更通知。需配套中台，Web 沿用 mp_handoff。

## 2.1.5 (2026-12-17)

- Web 自动广告归因在登录后同步 Adjust 回调中的广告名称和 ID，支持同来源补齐。需要配套中台接口。其他端仅同步发行版本号。

## 2.1.4 (2026-12-08)

- Web SDK 可选 `webMonitoringIdentityProvider`，非阻塞登记当前已登录浏览器的 Adjust Web 身份。新增 `syncWebMonitoringIdentity()`，用于用户授权变化或主动刷新。
- 新旧下单协议兼容，无需升级其他客户端。新能力随中台 2.1.4 Web 套件部署，旧订单不自动补写。

## 2.1.3 (2026-12-08)

- Web SDK 新增可选的短时多浏览器会话交接。页面会话就绪后生成地址栏链接，可重复兑换同一用户的正常会话；旧版交接流程和现有 SDK 默认行为不变。
- 已恢复会话可从中台续带非自然获客渠道及广告属性；保留目标页面的新广告来源，自然流不继承。
- 需先部署中台新接口，再启用 APP 的浏览器游客恢复和站点 SDK 的 `webSessionLink`。Android、iOS、Flutter 只同步统一版本号。

## 2.1.2 (2026-12-04)

- Web 新增可选 Adjust 广告归因采集，支持落地链接、按 APP 缓存及归因回调桥接。不影响未开启的项目。

## 2.1.1 (2026-12-03)

- Web startup events wait for login and send immediately after identification. Opt-in reliable batching adds IndexedDB recovery and an important-event fast lane. Registration and tracking protocols remain compatible.
- Native SDKs share the source package version without behavior changes.

## 2.1.0 (2026-11-27)

- Web 新增可选 `webSessionProvider`，凭业务会话静默恢复同一普通游客。无凭据时签发独立正常游客。原有 Web 和其他端接入不自动启用。

## 2.0.0 (2026-11-27)

- Flutter 公开 `MpApiException`，可从 `package:mp_tracker/mp_tracker.dart` 直接导入。异常继承 `StateError`，提供 HTTP `statusCode` 和可空的整数业务码 `code`。注销后的游客恢复继续通过 `MpAccountDeletedRecovery` 交付。
- Flutter 将依赖对齐至新版插件组合。其他三端同步 SDK 发布版本，沿用各自的接入要求。

### 重要：不兼容变更

Flutter 2.0.0 需要 Flutter 3.47+ 和 Dart 3.11+。Flutter Android 宿主需支持 Android API 24+、Java 17+ 和 AGP 9 内置 Kotlin；显式关闭过内置 Kotlin 的项目须启用。Flutter iOS 宿主需满足新版插件的 iOS 13+／Xcode 26.1.1+ 要求。仍使用旧工具链的项目继续锁定已发布的 1.x 版本。

升级顺序为先更新宿主工具链和部署目标，再固定 SDK 标签、刷新 `pubspec.lock` 并完整重建。上线前验证原安装上的会话和离线队列、Google 登录拒绝、注销恢复、两端原生构建及插件调用。Android 安全存储升级可能迁移本机密文，发布前用实机验证旧安装升级；回滚旧 SDK 时须单独验证旧版本能否读取已迁移的密文。中台接口和数据库无需迁移。

## 1.5.13 (2026-11-27)

- Flutter 提高兼容依赖版本下限：`http` 1.6.0、`crypto` 3.0.8、`package_info_plus` 8.3.1；`android_id` 更新到 0.4.1。宿主 Flutter 和 Dart 的最低版本继续为 3.29 和 3.7。
- Android 独立发布使用 Gradle 8.14.5、Kotlin 1.9.25。单元测试的 JSON-java 更新到 20260814。
- 四端 SDK 统一同步到 1.5.13；Web 无运行时依赖，iOS 使用原生框架。采集协议、会话及设备存储结构沿用原版。

## 1.5.12 (2026-11-27)

- Web SDK 读取采集网关的单条拒绝明细。坏事件出队后，有效事件和后续批次继续上报。可设置 `onEventRejected` 接收原因。
- Web SDK 在入队前冻结业务参数，可隔离无法序列化的事件。网络、服务端和整批鉴权失败仍保留待发送事件。
- 先升级采集网关，可让旧版 Web SDK 使用原有整批确认继续发送。Android、iOS 和 Flutter 同步版本，原生上报协议仍适用。

## 1.5.11 (2026-11-27)

- Web 新增 npm 依赖入口，同包导入 `MpTracker` 和 `MpClient`。已有 ZIP 和 script 标签集成继续可用。
- Android 增加 Maven AAR 发布。iOS 与 Flutter 增加私有 Git 标签发布，继续支持原有本地模块、Swift Package 和 path 接入。
- 安装渠道切换时沿用原初始化参数及原设备、登录会话和待发送事件缓存。

## 1.5.10 (2026-11-25)

- Web 与 Flutter Web 支持同一 APP 内的浏览器游客恢复。目标浏览器提交配对请求，原浏览器确认后签发原 `userId` 的正常游客会话。
- 宿主配置 `webRecovery: true` 并启用 APP 的「浏览器游客恢复」后，可在游客登录阶段处理 `40905`。SDK 方法新增 `createWebRecovery`、`beginWebRecovery`，确认、领取和重试沿用承接方法。

## 1.5.9 (2026-11-17)

- 四端新增 beginAdImpression / reportAdRevenue，冻结曝光身份和UTC毫秒时间，明确单次金额、微单位、eCPM和竞价CPM。
- 复用持久队列和原有采集链路；旧普通事件接口不变。服务器需升级广告收入模块后才可用于收益报表。


本文件记录四端 SDK 的统一版本。线上是否已发布以中台下载清单为准，版本日期不代表部署时间。

## 1.5.8 — 2026-11-16（当前来源上报与服务端窗口归因）

- 修复 1.5.7 将初始化 organic 固定后，后续广告来源无法上报的问题。四端新事件、登录及配置请求使用当前显式来源，中台按用户建号后 7 天内首个非自然量归因。
- 不再读取安装首次渠道缓存覆盖当前来源；保留安装ID、账号会话和历史离线事件内容，不重写已排队事件，不自动重算历史渠道。
- organic/web/ogannic 等自然量别名统一为 organic。来源需要宿主实际提供，不自动推断广告。
- **重要：行为调整**：SDK 的当前来源不再等同于用户首次渠道。原协议/API 保持；需要首次归因时读取用户 register_channel。实际业务端必须替换 SDK，单独升级中台无效。

### 重要：不兼容变更（依赖 1.5.7 安装级渠道固定的业务）

原来所有后续事件沿用安装首次值，现在 channel 表示当前明确来源，首次用户归因请使用 register_channel。升级前确认中台已启用 7 天窗口，随后替换业务端 SDK 及 CDN 文件；其他事件、账号、支付协议无需改造。验证“初始化 organic → 晚到广告 → 新事件带广告、旧队列保持 organic”，并检查窗口内用户主档首次非自然量仅写入一次。回滚旧 SDK 会恢复安装级固定；已完成的服务端用户归因不会自动回退，未上报的真实来源无法由旧 organic 数据还原。无需清除设备、会话和离线缓存。

## 1.5.7 — 2026-11-10（首次获客渠道与 organic 默认值）

- 四端在安装范围内首次初始化时保存 channel，并在安装、启动及后续所有事件、游客/正式账号创建请求中沿用。未传、空白或未知值统一为英文 organic。
- channel 必须在采集器初始化 commonFields 中提供；后续 setRuleContext、setCommonFields 或 MpClient 的同名参数不会覆盖首次值。刷新/重启后恢复保存值，其他规则字段仍可动态更新。
- 中台新用户 register_channel 保存首次获客渠道，不再写 guest/email 等登录方式；旧空渠道和历史登录方式值兼容归为 organic，现有真实渠道保留。旧事件快照不改写，重试仍保留原去重哈希。

## 1.5.6 — 2026-11-10（自动游客初始化）

- 创建四端 MpClient 后默认自动判断本地会话：无 Token 时调用游客登录并获取配置；已有 Token 时验证配置，不直接覆盖成游客。
- `autoGuestLogin=false` 可保留显式登录流程。Web `ready`、Flutter `ready` 及四端 `initializeSession` 可等待初始化；自动失败通过 `initializationError` / `onInitializationError` 观察。
- 自动初始化与手动游客登录合并同一次请求；显式正式登录、设置会话或关闭实例优先，晚到的游客响应不能覆盖新会话。缓存会话普通过期/停用不会在本次初始化中降级注册；本地存储读取失败不会假定新安装。
- 仅初始化埋点采集器不触发注册，需要同时创建 MpClient。业务端升级 SDK 后，应等待初始化完成再调用依赖登录态的接口。

## 1.5.5 — 2026-11-10（注销会话自动注册新游客）

- 四端 MpClient 在已认证请求收到服务端明确注销状态 40108 后，自动创建新的游客 ID 并刷新用户上下文。普通过期、封禁、停用和权限错误不会触发。
- 恢复凭据绑定原 APP、设备和客户端；并发及重试复用同一替代游客。注销恢复跳过 Web 指纹归因，避免把用户接到其他游客上。
- refresh/getUserInfo 返回新游客的数据；其他旧请求报可识别的账号切换错误，不自动重放支付、账号绑定等操作。恢复过程出现换号时丢弃旧响应。
- 需要先部署新版中台，再升级业务实际使用的 SDK。已成功调用 deleteAccount 的主动注销仍返回回执并清本地会话，不立即自动注册。
- 旧版中台已经擦除 Token 哈希的历史注销记录无法反向识别；该类旧会话需业务端先显式游客登录一次。

## 1.5.4 — 2026-11-10（Web 游客登录前匹配）

- Web/H5 与 Flutter Web 在游客登录时传递最小设备条件，让服务端在创建用户之前匹配已有游客。匹配成功返回相同 userId，isNewUser=false，不再先创建一个新游客。
- 设备条件匹配的会话标记为受限游客，资料、订单、权益、账号绑定和业务票据仍要求身份验证；会员状态不能只按 userId 推断。正常原浏览器会话和原生客户端行为不变。
- 需要先升级中台后端，再更新业务站点实际使用的 SDK；老 SDK 请求不带 webContext 时保持原有游客创建流程。

## 1.5.3 — 2026-11-09（浏览器批次上限50条）

- Web/H5 默认每批50条，配置更大值时限制为50；离线缓存和失败重试沿用同一数量上限，不截断队列。
- Flutter Web 的有效批次同样限制为50，Android/iOS原生上限保持100，采集服务端协议无需变更。
- 数量上限不代表固定请求字节数，较大的事件属性仍可能超过浏览器keepalive额度。业务端需更新实际使用的SDK文件或构建包。

## 1.5.2 — 2026-11-09（Flutter 初始化并行与耗时定位）

- Flutter 包信息、设备信息、网络状态及本地偏好读取并行启动；设备、网络等待上限各2秒。包信息和偏好读取上限各5秒，原生构建号缺失或不匹配仍停止初始化。
- 稳定设备标识读取有5秒超时，失败不生成替代ID；关键持久化写入继续等待实际结果，避免超时后写入竞争。
- 可选 onTiming 回调记录阶段、耗时毫秒和成功状态，包含初始化、会话恢复、游客登录及配置HTTP请求；回调异常隔离，不自动上传日志。
- Android 缓存本进程应用包信息，避免生成每个默认事件时重复查询。Web/iOS 没有相同的异步插件串行链，本次保持现有初始化流程。
- 现有初始化与登录接口兼容，登录、会员和支付仍以服务端确认结果为准；启动默认事件身份关联机制不变。

## 1.5.1 — 2026-11-09（启动事件身份就绪）

- 四端首次启动的安装、启动和页面事件等待首个已验证用户，最多60秒；仅为本次进程尚未发送的匿名默认事件补充用户ID，原ID、时间及其他字段不变。
- 超时释放匿名上报；不改写恢复的离线历史、登录前业务事件或已绑定账号事件。显式清除会话取消待关联；后续切号不重归属。
- Web 需同时升级 tracker/client 脚本；原生与 Flutter 需升级业务 APP 中的 SDK。中台服务端及采集协议无需变更。

## 1.5.0 — 2026-11-06（Web 与 APP 跨端承接）

- 新增可选跨端承接：自建应用链接与 AppsFlyer／Adjust 回调参数适配；Web 游客显式确认后领取同一用户的原生会话，原账号、安装关联与订单不自动合并。
- 四端业务 SDK 增加请求绑定、安全持久化、状态查询、领取重试及本地 ACK。H5 提供配对确认组件；Android 提供 Google Play Install Referrer 2.2 接入。
- 后台 APP 管理增加按 APP 配置、历史回退及独立事件记录；来源线索不冒充已核验归因。需要中台、管理前端、SDK 及业务宿主链接配置联动升级。
- 详见 [Web与APP跨端承接](../docs/Web与APP跨端承接.md)。原生真机、真实服务商和 Flutter 宿主集成需按文档验收。

## 1.4.0 — 2026-11-04（只读用户国家与可选采集鉴权）

- 用户国家统一读取服务端 `ip_country`（ISO 两位码或 null），首次建号仅按可信 IP 采集；客户端 country/country_code 继续兼容但已弃用于用户国家，语言与地区不兜底。
- 四端 MpClient 在 tracker 与业务 API 使用同一网关时，为采集请求提供当前 Bearer 会话；Web 直连使用共同继承的入口。不同地址与独立 tracker 保留匿名上报。
- 服务端逐条核验 APP + 事件 user_id 后附加保存的国家；无可靠归属时为 null。Token 只在请求头使用，不进入离线事件；切号不改写旧 user_id，重试保持 event_id 与首次接收的国家快照。
- 新增可选 setCollectionTokenProvider 适配接口；Flutter 原自定义传输接口保持兼容，可额外实现 AuthenticatedTrackerTransport。同步四端版本、下载包标签及接入示例；先部署中台再升级 SDK。登录、支付、退出及现有缓存作用域保持兼容。

## 1.3.0 — 2026-11-03（受限游客恢复）

- 四端 MpClient 新增可选 guestRestoreMode: same_user_restricted；默认不启用，旧流程保持原行为。
- 新模式下，游客升级绑定 Google 后退出可恢复原 userId，但 sessionType 为 guest；正式资料、订单、钱包、订阅和会员权益需要再次 Google 登录。
- loginOrBindIdentity 新增 account_reauthenticated / accountSwitched=false 结果；保留两种旧结果，新版在更换Token前验证服务端模式协商。
- 40307 表示需要正式认证，不清除当前有效游客Token。账号状态必须读取 sessionType，不能仅凭 userId、accountType 或 hasSession 判断。
- 同步中台会话/安装关联的增量升级、权限检查、业务会话撤销及文档；先部署中台，再按需升级 SDK 并显式启用。

## 1.2.0 — 2026-11-02（Google游客升级与已有账号登录）

- 四端新增loginOrBindIdentity，单次Google授权后由中台自动升级当前游客或登录已有账号，不合并数据。
- 新方法保留action/accountSwitched与登录字段，更新Token和埋点身份，并刷新新账号配置；配置临时失败返回configurationRefreshRequired，避免重复授权。旧方法保持原返回约定。
- 后端新增POST /client/accounts/login-or-bind，要求有效且APP/设备/平台一致的游客会话；验签和nonce只验证一次，事务内解析身份归属。仅支持Google。
- 同步接口、策略、各端示例和业务会话切换说明。新后端先上线，再升级接入端SDK；旧客户端不受新增接口影响。

## 1.1.0 — 2026-10-29（版本管理首次规范化）

### 本次新增

- Web、Android、iOS、Flutter 共用 `sdks/VERSION`，埋点 `sdk_version`、公开查询常量及包描述统一。
- Web 的 MpTracker 和 MpClient 均提供 `sdkVersion`，仍只需原有两个 JS 文件。
- 下载文件名包含版本；包内提供 `SDK-MANIFEST.json`、`sdks/VERSION` 和本更新记录，记录内容标识与逐文件 SHA-256。
- 文档中心与下载清单显示版本和内容标识；构建校验版本一致性，避免只修改一个端。

### 当前版本包含的既有能力

以下功能此前已陆续加入源码，但当时仍沿用 1.0.0，不能据此认定所有旧 1.0.0 包都具备这些能力：

- 账号登录、会话恢复、绑定、退出和注销相关封装，以及业务系统接入能力。
- Android 可选 Google 广告 ID 接入，设备 ID 与广告 ID 分离。
- 规则与上报字段共用取值，规则使用应用整数构建号 `versionCode`。
- Web 浏览器直连中台的 `directBaseUrl`，保持原设备标识及会话存储作用域。

### 升级说明

- 各端使用同一下载包内的配套文件，Web 同时更新 mp-tracker.js 和 mp-client.js。
- 本次版本管理不改变应用构建号、设备标识、Token、存储键或业务请求协议。
- 更新中台不会自动替换业务网站／APP 已集成的 SDK，需要接入方更新并发布。
- SDK 版本不等于中台版本或 Git 分支名；不能仅凭历史 1.0.0 判断功能或新旧。

## 1.0.0 — 历史版本（未建立完整发布记录）

四端曾使用固定的 1.0.0，期间存在多次功能修改，未逐次递增版本。无法可靠还原每个历史下载包的独立版本日期；请通过原文件内容或当时的代码提交核对，不补造历史发布记录。

## 2.1.6 广告归因名称和 ID

Web 开启 autoAdAttribution 时，落地页和 Adjust 返回的 campaign、adgroup、creative 末尾半角或全角括号内的 5–32 位数字拆到对应的 _id 字段，按字符串保存。已有独立 ID 冲突时保留原值。旧 SDK 归因在服务端兼容读取。分析按当前 APP 和渠道内的层级 ID 显示名称（ID）。缺少 ID 的历史属性需通过 AcquisitionBackfill 先预览再应用，仅在同一渠道及上级名称和 ID 完整匹配且候选唯一时补齐。原始事件不改写。
