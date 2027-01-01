// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Chinese (`zh`).
class AppLocalizationsZh extends AppLocalizations {
  AppLocalizationsZh([String locale = 'zh']) : super(locale);

  @override
  String get tabTimeline => '时间线';

  @override
  String get tabLive => '实时';

  @override
  String get tabPeople => '人物';

  @override
  String get interfaceTitle => '界面';

  @override
  String get appInterface => 'App 界面';

  @override
  String get webInterface => '网页界面';

  @override
  String get webUnavailable => '此版本或服务器暂不支持网页界面';

  @override
  String get backToApp => '返回 App 界面';

  @override
  String get webLoadFailed => '网页加载失败，已返回 App 界面';

  @override
  String get webTimeout => '网页超时或没有内容，已返回 App 界面';

  @override
  String get webOutOfScope => '网页超出服务器范围，已返回 App 界面';

  @override
  String get tabMe => '我的';

  @override
  String get savedNextRecording => '已保存，下次开始录音时生效';

  @override
  String get saved => '已保存';

  @override
  String get noMicPermission => '没有麦克风权限';

  @override
  String cannotStartRecording(Object message) {
    return '无法开始录音 $message';
  }

  @override
  String get refresh => '刷新';

  @override
  String get settings => '设置';

  @override
  String get recorder => '录音设备';

  @override
  String get notSignedIn => '还没登录';

  @override
  String get upload => '上传与处理';

  @override
  String get about => '关于';

  @override
  String get catchingUp => '补传中';

  @override
  String get notConnected => '未连接';

  @override
  String get connected => '已连接';

  @override
  String get stopping => '停止中';

  @override
  String get notRecording => '未在录音';

  @override
  String statePaused(Object minutes) {
    return '已暂停 · $minutes 分钟后继续';
  }

  @override
  String stateCatchingUp(Object time) {
    return '补传中 · 还剩约 $time';
  }

  @override
  String get stateAway => '录音设备不在附近';

  @override
  String stateAwaySince(Object time) {
    return '录音设备不在附近 · 上次 $time 在线';
  }

  @override
  String get statePausedAway => '已暂停 · 不在附近';

  @override
  String statePausedAwaySince(Object time) {
    return '已暂停 · 不在附近（上次 $time 在线）';
  }

  @override
  String get awayHelp => '它照常录到自己的卡里，回到手机附近后自动补传';

  @override
  String get phoneMic => '手机麦克风';

  @override
  String get backlog => '待补传';

  @override
  String get allSynced => '已同步';

  @override
  String aboutTime(Object time) {
    return '约 $time';
  }

  @override
  String get signal => '信号';

  @override
  String get signalStrong => '强';

  @override
  String get signalFair => '中';

  @override
  String get signalWeak => '弱';

  @override
  String get deviceDetails => '设备详情';

  @override
  String get starting => '正在启动';

  @override
  String piecesPending(Object count) {
    return '待传 $count 块';
  }

  @override
  String waitingLastPieces(Object count) {
    return '等最后 $count 块传完';
  }

  @override
  String uploadingLeftover(Object count) {
    return '正在补传 $count 块';
  }

  @override
  String recordingError(Object error) {
    return '录音错误 $error';
  }

  @override
  String interruptedRecovered(Object time) {
    return '$time 被系统中断过，已恢复';
  }

  @override
  String get stop => '停止';

  @override
  String get startRecording => '开始录音';

  @override
  String get emptyNotSignedIn => '扫码登录或填好 Token 后显示';

  @override
  String get goToSettings => '去设置';

  @override
  String get pageLoadFailed => '加载失败，点重试';

  @override
  String unbindIosForget(Object name) {
    return 'iPhone 自己的配对记录 App 删不掉：之后到 设置 › 蓝牙 › $name › 忽略此设备；以后要在这台 iPhone 上再绑定它，必须先忽略。';
  }

  @override
  String get cancel => '取消';

  @override
  String get remove => '移除';

  @override
  String get removeRecorder => '移除这台设备';

  @override
  String get removeRecorderSub => '这台手机不再连接它，不影响其他设备和手机麦克风';

  @override
  String removeRecorderTitle(Object name) {
    return '移除 $name？';
  }

  @override
  String get removeRecorderBody =>
      '这台手机将不再连接它，不影响其他设备和手机麦克风。设备里的录音不会删除，同账号的其他手机不受影响。\n\n如需重新配对或交给他人，长按录音豆按键 10 秒（进入绿灯呼吸配对模式）。';

  @override
  String get removeBeanBody =>
      '这台手机将不再连接这颗录音豆，不影响其他设备和手机麦克风。录音豆本身和里面未取回的录音都不会更改。';

  @override
  String get resetPairing => '重置设备蓝牙配对';

  @override
  String get resetPairingSub => '仅在无法长按设备按键时使用：清除设备上的手机配对，保留设备里的录音';

  @override
  String get resetPairingOffline => '连上录音设备后可用';

  @override
  String get connectedCatchingUp => '已连接 · 补传中';

  @override
  String get syncing => '同步中';

  @override
  String get connecting => '连接中';

  @override
  String cardFreeOf(Object total) {
    return '可用，共 $total';
  }

  @override
  String get addRecorder => '添加录音设备';

  @override
  String get addAgain => '重新添加';

  @override
  String get notBound => '未绑定';

  @override
  String get recorderUnboundHelp =>
      '录音设备绑定到这台手机后开始录音：手机在附近时实时上传，不在时存进它的卡里，回来后在后台自动补传，实时上传照常。没绑定时它不录音，现在用的是手机麦克风。';

  @override
  String get kickedChip => '配对已失效';

  @override
  String get kickedHelp => '配对已失效，这台手机已停止自动重连。请确认设备在手边后重新添加。';

  @override
  String kickedIosForget(Object name) {
    return '重新添加前，先到 iPhone 设置 › 蓝牙 › $name › 忽略此设备。';
  }

  @override
  String get recorderHelp =>
      '录音设备开着就一直在录：手机在附近时实时上传，不在时存进它的卡里，回来后在后台自动补传，实时上传照常。需要时可以暂停。';

  @override
  String get pauseRecording => '暂停录音';

  @override
  String get pauseNeedsLink => '连上录音设备后可以暂停';

  @override
  String pausedResumesIn(Object minutes) {
    return '已暂停，还剩 $minutes 分钟，到时自动继续';
  }

  @override
  String get recordingNow => '正在录音';

  @override
  String get liveListening => '实时监听';

  @override
  String get listenOnPhone => '在这台手机上听';

  @override
  String get listenNeedsLink => '连上录音设备后可以听';

  @override
  String get listenHelp => '建议戴耳机；收起或离开本页自动关闭';

  @override
  String get battery => '电量';

  @override
  String get card => '存储卡';

  @override
  String get offlineSync => '离线录音同步';

  @override
  String get fetchingCard => '正在取回卡上的录音';

  @override
  String get syncLiveHelp => '后台补传，实时上传照常';

  @override
  String syncFirstHelp(Object left) {
    return '取完正在录的这段（还差 $left）就开始实时上传';
  }

  @override
  String get syncIdleHelp => '连上后自动取回离线录音';

  @override
  String get deviceManagement => '设备管理';

  @override
  String get listenWaiting => '等录音设备的声音和对时……';

  @override
  String get listenTime => '时间';

  @override
  String get listenLevel => '电平';

  @override
  String get listenHum => '哼声';

  @override
  String get listenZeros => '全0';

  @override
  String get listenClipped => '满幅';

  @override
  String get listenLost => '丢失';

  @override
  String get listenDelay => '延迟';

  @override
  String listenLegend(Object queued) {
    return '延迟里有 $queued ms 是手机上的缓冲';
  }

  @override
  String get firmwareUpdate => '固件更新';

  @override
  String get downloadingFirmware => '正在下载固件';

  @override
  String downloadFailed(Object error) {
    return '下载失败：$error';
  }

  @override
  String get updateFirmware => '升级固件';

  @override
  String get unknown => '未知';

  @override
  String modelMatches(Object model) {
    return '型号一致：$model';
  }

  @override
  String modelMismatch(Object model, Object firmwareModel) {
    return '型号不符：录音设备是 $model，固件是 $firmwareModel，不能升级';
  }

  @override
  String get unplugUsbFirst => '先拔掉录音设备的 USB：插着 USB 升级会卡在擦除';

  @override
  String get keepBattery => '电量保持在 30% 以上';

  @override
  String keepBatteryNow(Object battery) {
    return '电量保持在 30% 以上（现在 $battery%）';
  }

  @override
  String get updateTakesMinutes => '升级要几分钟：手机放在录音设备旁边，别关 App；期间不录音也不同步';

  @override
  String get updateFailedHelp => '中途失败、录音设备不见了：再点升级也连不上，请连接电脑按官网教程通过 USB 恢复';

  @override
  String get startUpdate => '开始升级';

  @override
  String get forceLowBatteryAction => '忽略低电继续';

  @override
  String get forceLowBatteryTitle => '忽略低电限制继续升级？';

  @override
  String forceLowBatteryBody(Object min, Object minVolts) {
    return '当前电量或电压低于建议值（$min% / $minVolts V）。若实际电量不足，升级中途断电会中断更新；仅在确认电量读数异常或设备实际有电时强制继续。';
  }

  @override
  String get forceLowBatteryConfirm => '仍要升级';

  @override
  String get dfuUsbIdleWarn => '已插电 · 充电异常：虽已插电但电池电量极低或未检出，升级期间切勿碰触充电线以免断电';

  @override
  String dfuUsbIdleWarnNow(Object reading) {
    return '已插电 · 充电异常（当前 $reading）：虽已插电但电池电量极低或未检出，升级期间切勿碰触充电线以免断电';
  }

  @override
  String seconds(Object seconds) {
    return '$seconds 秒';
  }

  @override
  String minutesSeconds(Object minutes, Object seconds) {
    return '$minutes 分 $seconds 秒';
  }

  @override
  String get checking => '检查中';

  @override
  String get updateAvailable => '有新版本';

  @override
  String get upToDate => '已是最新';

  @override
  String get noFirmware => '没有固件';

  @override
  String get version => '版本';

  @override
  String get currentVersion => '当前版本';

  @override
  String get versionNotKnownYet => '还不知道：连上录音设备后读取';

  @override
  String get latestVersion => '最新版本';

  @override
  String releasedAt(Object when) {
    return '发布于 $when';
  }

  @override
  String lookupFailed(Object error) {
    return '查不到：$error';
  }

  @override
  String get askingServer => '正在查服务器';

  @override
  String noFirmwareFor(Object model) {
    return '服务器上还没有 $model 的固件';
  }

  @override
  String get lrP1UsbOnly => 'LR-P1 只能通过 USB 升级，请连接电脑按官网教程操作（蓝牙升级中途断开，也用这个办法恢复）';

  @override
  String get updateToLatest => '升级到最新版本';

  @override
  String get alreadyLatest => '已是最新版本';

  @override
  String get changelog => '更新日志';

  @override
  String get noReleases => '还没有发布过的版本';

  @override
  String get tagLatest => '最新';

  @override
  String get tagCurrent => '当前';

  @override
  String get noNotes => '没有说明';

  @override
  String get recentUpdates => '最近的升级';

  @override
  String get noUpdates90Days => '最近 90 天没有升级过';

  @override
  String get succeeded => '成功';

  @override
  String get failed => '失败';

  @override
  String get noResult => '没有结果';

  @override
  String took(Object duration) {
    return '用时 $duration';
  }

  @override
  String serverNoTask(Object device) {
    return '服务端还没有 $device 的处理任务';
  }

  @override
  String serverStatusFailed(Object error) {
    return '取不到服务端状态：$error';
  }

  @override
  String hoursMinutes(Object hours, Object minutes) {
    return '$hours 小时 $minutes 分';
  }

  @override
  String minutes(Object minutes) {
    return '$minutes 分钟';
  }

  @override
  String get recordingUploading => '录音中，边录边传';

  @override
  String get recordingUploadsPaused => '录音中，上传已暂停';

  @override
  String get uploadsPausedChip => '上传已暂停';

  @override
  String get uploading => '正在上传';

  @override
  String get waitingToUpload => '等待上传';

  @override
  String get allUploaded => '已全部上传';

  @override
  String get toUpload => '待传';

  @override
  String pieces(Object count) {
    return '$count 块';
  }

  @override
  String get noBacklog => '没有积压';

  @override
  String pendingSub(Object size, Object when) {
    return '$size · 最早录于 $when';
  }

  @override
  String get sentThisRun => '本次已传';

  @override
  String get sinceStart => '这次开机以来';

  @override
  String get uploadNow => '立即上传';

  @override
  String get serverProcessing => '服务端处理';

  @override
  String get loading => '加载中…';

  @override
  String get caughtUp => '已追上，录音都已转写';

  @override
  String serverBehind(Object span, Object queued) {
    return '还有 $span 录音待处理 · 排队 $queued 块';
  }

  @override
  String finalsHeld(Object when, Object backlog) {
    return '定稿停在 $when，等手机在后台补传卡里更早的录音$backlog，补完再接着定稿；初稿和实时分析照常';
  }

  @override
  String backlogLeft(Object size) {
    return '（还有 $size）';
  }

  @override
  String backlogLeftEta(Object size, Object eta) {
    return '（还有 $size，约 $eta）';
  }

  @override
  String etaDone(Object span) {
    return '预计约 $span 后完成';
  }

  @override
  String get received => '已收到';

  @override
  String get finalized => '已定稿';

  @override
  String bindTitle(Object name) {
    return '绑定 $name？';
  }

  @override
  String get pairConfirmV2 =>
      '请核对设备名。这台录音设备将绑定到当前账号，其他账号无法连接。若以后换绑到新账号，会先请你确认，再清除设备内的旧录音。';

  @override
  String get pairConfirm => '请核对设备名。将通过普通蓝牙配对并连接使用，无需额外账号验证。';

  @override
  String get beanConfirm => '请核对录音豆名称。本机将直接通过蓝牙连接录音，不会更改原厂绑定。';

  @override
  String get sameName => '发现同名设备，请分开后重扫';

  @override
  String get ownershipDenied => '无法连接这台录音设备。请确认它已绑定当前账号，或长按录音豆按键 10 秒后重试。';

  @override
  String get accountUnverified => '暂时无法验证账号，请联网重试。仍无法连接时，请重新登录。';

  @override
  String get recorderUnreachable => '没有连上这台录音设备。请确认它已开机并在手机附近，然后重试。';

  @override
  String get clearPending => '设备尚未确认清除配对，请靠近设备后重试';

  @override
  String get clearConfirmed => '已清除设备上的配对';

  @override
  String get managedClear => '已清除设备上的配对';

  @override
  String get allow => '允许';

  @override
  String get bluetoothOff => '蓝牙没有打开：打开后这里会开始找录音设备';

  @override
  String get permissions => '权限';

  @override
  String get permBluetooth => '蓝牙';

  @override
  String get permNearbyDevices => '附近的设备';

  @override
  String get permBluetoothWhy => '找到并连接录音设备';

  @override
  String get permNotifications => '通知';

  @override
  String get permNotificationsWhy => '后台连接录音设备时要显示一条通知';

  @override
  String get permBackground => '后台运行';

  @override
  String get permBackgroundWhy => '不受电池优化限制，录音设备才能整天连着';

  @override
  String get permXiaomi => '小米：锁定 App';

  @override
  String get xiaomiLockHow =>
      '在最近任务里长按 AllDayRec → 锁定，一键清理和上滑清理就不会关掉它。再打开自启动，省电策略设为「无限制」。';

  @override
  String get xiaomiAutostart => '自启动';

  @override
  String get xiaomiPowerSaver => '省电策略';

  @override
  String get xiaomiDone => '我已设置';

  @override
  String get cleanedTitle => '刚才被系统清理关掉了';

  @override
  String cleanedBody(Object time) {
    return '$time 小米的清理把 AllDayRec 停了，断开的这段没录上。';
  }

  @override
  String get gotIt => '知道了';

  @override
  String get addRecorderHelp =>
      '打开录音设备（插上充电线即可）。没绑定的录音设备蓝灯慢闪，名字印在它身上，或看标着「最近」的那台。';

  @override
  String get searchingNearby => '正在找附近的录音设备…';

  @override
  String get signalNear => '就在旁边';

  @override
  String get signalMid => '附近';

  @override
  String get signalFar => '较远';

  @override
  String get signalLost => '信号弱，暂时找不到';

  @override
  String get busyOtherPhone => '请先在原手机暂停重连';

  @override
  String get boundOtherPhone => '已有配对';

  @override
  String get oldFirmware => '旧固件，状态未知';

  @override
  String get bind => '绑定';

  @override
  String get nearest => '最近';

  @override
  String get server => '服务器';

  @override
  String get serverAddress => '服务器地址';

  @override
  String get startServer => '我还没有服务器';

  @override
  String get nearbyServers => '附近的服务器';

  @override
  String get searchingServers => '正在查找附近的服务器…';

  @override
  String get noServersFound => '未发现服务器。请检查本地网络权限，或扫码、手动连接。';

  @override
  String get manualConnect => '手动连接';

  @override
  String get pairCheck => '核对数字';

  @override
  String get pairPrompt => '请在电脑或网页上核对数字。相同才点「允许」，不同请拒绝。请求两分钟内有效。';

  @override
  String get pairRejected => '电脑已拒绝连接。';

  @override
  String get pairExpired => '请求已过期或已使用，请重新连接。';

  @override
  String get pairForbidden => '配对未开启或网络受限。请用局域网或 Tailscale 直连，避开公网和代理。';

  @override
  String get pairLimited => '请求过于频繁，请稍后重试。';

  @override
  String get pairInvalid => '核对失败，请重新连接。';

  @override
  String get pairUnavailable => '无法配对，请检查网络或改用扫码连接。';

  @override
  String get serverFound => '已验证服务器新地址，继续上传。';

  @override
  String get startOpenFailed => '无法打开浏览器。';

  @override
  String get connectServer => '连接服务器';

  @override
  String get connectAction => '连接';

  @override
  String get connectionRequired => '请先连接服务器';

  @override
  String get uploadsPaused => '上传已暂停，连接后可继续。';

  @override
  String get noMicInput => '未检测到麦克风声音，请检查静音设置或音频输入。';

  @override
  String get invalidServer => '请输入完整的 HTTP 或 HTTPS 地址。';

  @override
  String get tokenRequired => '请输入访问令牌。';

  @override
  String get hideToken => '隐藏令牌';

  @override
  String get showToken => '显示令牌';

  @override
  String get serverHint => 'https://example.com';

  @override
  String get commandOffline => '录音设备未连接，请确认设备已开机并在手机附近。';

  @override
  String get scanCode => '扫描二维码';

  @override
  String get recorderCommand => '允许服务器向这台录音设备发送设置命令吗？';

  @override
  String get allowCommand => '允许';

  @override
  String get scanToSignIn => '扫码连接';

  @override
  String get connectIntro => 'AllDayRec 把日常对话录下来，整理成文字、摘要和待办。录音存在你自己的服务器上。';

  @override
  String get scanHint => '在服务器网页打开「连接手机」，即可显示二维码。';

  @override
  String get noServerYet => '还没有服务器？';

  @override
  String get viewDemo => '先看演示';

  @override
  String get setupGuide => '搭建教程';

  @override
  String get demoUrl => 'https://alldayrec.suyiiyii.top/demo/';

  @override
  String get setupGuideUrl =>
      'https://alldayrec.suyiiyii.top/tutorial/first-run.html';

  @override
  String get deviceName => '设备名';

  @override
  String get deviceNameHelp => '取自系统设置里的手机名称；连接录音设备时，将使用录音设备名称';

  @override
  String get recordingSection => '录音';

  @override
  String get lockScreenTalk => '通知与锁屏显示';

  @override
  String get lockScreenTalkHelp =>
      '正在进行的对话和实时 AI 总结默认静默显示在通知和锁屏上。如需在锁屏隐藏内容，请在系统通知隐私设置中开启隐藏敏感内容';

  @override
  String get copiesOff => '不保留';

  @override
  String get copiesThree => '3 天';

  @override
  String get copiesThirty => '30 天';

  @override
  String get copiesForever => '一直保留';

  @override
  String get copiesExternal => '已选文件夹 · 长期保留';

  @override
  String get copiesAfterAck =>
      '只管这台手机上已上传录音的额外副本，不影响你的服务器上已保存的录音。保留时间从服务器确认收到时起算。待上传的录音不会清理。';

  @override
  String get copiesUpgrade =>
      '只管这台手机上已上传录音的额外副本，不影响你的服务器上已保存的录音。以前的副本一直保留，请选择保留时间。选 3 天或 30 天后，旧副本也会从今天起倒计时清理。待上传的录音不受影响。';

  @override
  String get copiesPick => '选择长期保存文件夹';

  @override
  String get copiesFiles => '可选 iCloud 云盘。只在所选位置保留，不自动清理。';

  @override
  String get copiesProvider => '只在所选位置保留，不自动清理。';

  @override
  String get copiesFailed => '部分已上传录音暂存在 App 内，请到设置中重试。';

  @override
  String get copiesTemporary => '暂存的录音副本';

  @override
  String get copiesConfirmRemoval =>
      '仅移除这台手机上的暂存副本。服务器已收到这些录音，不受影响。待上传的录音会保留在手机上。';

  @override
  String get copiesRetryLocal => '请释放空间后重试，将暂存副本保存到这台手机。';

  @override
  String get copiesRetryFolder => '请检查文件夹权限或重新选择文件夹，再重试保存。';

  @override
  String get copiesRetryOff => '已关闭保留。点重试可移除这台手机上的暂存副本，只处理服务器已确认收到的录音。';

  @override
  String get copiesRemoveTitle => '移除暂存副本？';

  @override
  String get copiesRemove => '移除副本';

  @override
  String get copiesLow => '手机剩余空间不足 1 GB。请尽快腾出空间，以免录音中断。';

  @override
  String get copiesFull => '录音写入失败。请腾出空间后重新开始录音。待上传录音已保留。';

  @override
  String get dfuUsbRequired => '当前设备版本需用电脑连接 USB 更新';

  @override
  String get dfuBootUnknown => '无法读取设备版本，蓝牙更新可能卡住，建议取消并通过电脑 USB 更新';

  @override
  String get localNetworkDenied => '请在系统设置中允许附近设备权限，以连接局域网服务器。';

  @override
  String get keepRecordings => '在手机上保留录音副本';

  @override
  String get keepRecordingsIos =>
      '上传后存到「文件」App › 我的 iPhone › AllDayRec › recordings › 日期';

  @override
  String keepRecordingsAndroid(Object dir) {
    return '上传后存到 Android/data/$dir/files/recordings/日期/';
  }

  @override
  String get pieceLength => '录音分段时长';

  @override
  String piecesIos(Object foreground, Object background) {
    return '前台 $foreground 秒 · 后台 $background 秒';
  }

  @override
  String piecesAndroid(Object foreground, Object background, Object screenOff) {
    return '前台 $foreground 秒 · 后台 $background 秒 · 熄屏 $screenOff 秒';
  }

  @override
  String get save => '保存';

  @override
  String get notSignInQr => '不是登录二维码，请在网页的「连接手机」里扫';

  @override
  String get pickFromAlbum => '从相册选择';

  @override
  String get qrCameraUnavailable => '相机不可用。请在系统设置中检查相机权限，或从相册选图。';

  @override
  String get noQrInPhoto => '图片里没找到二维码';

  @override
  String get onBattery => '用电池';

  @override
  String get charging => '充电中';

  @override
  String get charged => '已充满';

  @override
  String get chargeAnomaly => '已插电 · 充电异常';

  @override
  String caseBattery(Object percent) {
    return '充电仓 $percent%';
  }

  @override
  String get cardFullTile => '已满';

  @override
  String get cardFullSub => '离线录音已停止';

  @override
  String get cardBusyTile => '暂不可用';

  @override
  String get cardBusySub => '在电脑上推出，再拔掉 USB 线';

  @override
  String get cardNoneTile => '没插卡';

  @override
  String get cardNoneSub => '手机不在旁边时录不下来';

  @override
  String get cardErrorTile => '出错';

  @override
  String get cardErrorSub => '重插或换一张卡';

  @override
  String get cardBlankTile => '未格式化';

  @override
  String get cardBlankSub => '格式化后才能离线录音';

  @override
  String get cardForeignTile => '无法识别';

  @override
  String get cardForeignSub => '先在电脑上备份，再格式化';

  @override
  String get cardFormattingTile => '格式化中';

  @override
  String get formatCard => '格式化存储卡';

  @override
  String get formatCardTitle => '格式化存储卡？';

  @override
  String formatCardBody(String size, String fs) {
    return '卡上原有的内容会全部清空，没法恢复。\n\n容量 $size，格式化成 $fs，约需几十秒；期间录音只走实时上传，请让手机待在录音设备旁边。';
  }

  @override
  String get formatCardGo => '清空并格式化';

  @override
  String get formatCardWait => '正在格式化，约需几十秒，请让手机待在录音设备旁边';

  @override
  String formatCardDone(String size) {
    return '格式化完成，容量 $size。录音设备已开始往卡上录音。';
  }

  @override
  String get formatFailHasFs => '没有格式化：卡上现在有文件系统或分区，卡上的内容都还在。';

  @override
  String get formatFailChanged => '没有格式化：录音设备里的卡换过了。请再看一眼卡的容量，重新点格式化。';

  @override
  String get formatFailNoCard => '没有格式化：录音设备读不到卡。请把卡拔出来重新插好再试。';

  @override
  String get formatFailWrite => '格式化没有成功：卡写不进去，可能坏了。请换一张卡。';

  @override
  String get formatFailNoAnswer =>
      '录音设备没有回应，可能断开了。等它重新连上后看存储卡状态：显示“未格式化”就再试一次。';

  @override
  String get ok => '知道了';

  @override
  String advBattery(Object volts) {
    return '电池 $volts V';
  }

  @override
  String get advCardOk => '卡正常';

  @override
  String get advCardFull => '卡满';

  @override
  String get advCardError => '卡出错';

  @override
  String get allowInstalls => '在打开的设置里允许安装未知应用，回来再点这里';

  @override
  String cannotOpenInstaller(Object error) {
    return '没法打开安装界面：$error';
  }

  @override
  String downloadFailedRetry(Object error) {
    return '下载失败：$error，点这里重试';
  }

  @override
  String downloadingApp(Object version, Object done, Object total) {
    return '正在下载新版本 $version · $done / $total MB';
  }

  @override
  String get waitingForNetwork => '等待网络，连上后自动继续';

  @override
  String appUpdate(Object version, Object size) {
    return '有新版本 $version$size，点这里更新';
  }

  @override
  String appUpdateSize(Object mb) {
    return '（$mb MB）';
  }

  @override
  String get notToday => '今天不再提示';

  @override
  String get checkUpdate => '检查更新';

  @override
  String get update => '更新';

  @override
  String updateNewer(Object version, Object size, Object mine) {
    return '有新版本 $version$size，当前是 $mine';
  }

  @override
  String appUpToDate(Object version) {
    return '已是最新版本 $version';
  }

  @override
  String get updateUnauthorized => '登录已失效，请重新扫码登录后再试';

  @override
  String get updateNoApk => '服务器上还没有安卓安装包';

  @override
  String updateOffline(Object error) {
    return '连不上服务器，检查网络后再试（$error）';
  }

  @override
  String updateCheckFailed(Object error) {
    return '检查失败：$error';
  }

  @override
  String iosUpdateHow(Object version) {
    return '当前版本 $version。iPhone 版通过 App Store 更新。';
  }

  @override
  String fdroidUpdateHow(Object version) {
    return '当前版本 $version。这一版从 F-Droid 安装，更新也在 F-Droid 里进行。';
  }

  @override
  String storeUpdateHow(Object version) {
    return '当前版本 $version。这是应用商店版本，更新由应用商店提供。';
  }

  @override
  String get resume => '继续';

  @override
  String get pause15Min => '暂停 15 分钟';

  @override
  String get oneHour => '1 小时';

  @override
  String get pause1Hour => '暂停 1 小时';

  @override
  String get linkScanning => '正在找录音设备';

  @override
  String linkScanningName(Object name) {
    return '正在找 $name';
  }

  @override
  String get linkBluetoothOff => '蓝牙已关闭';

  @override
  String get linkNoPermission => '没有蓝牙权限：在 设置 › AllDayRec 里允许蓝牙';

  @override
  String get linkUnbound => '未绑定录音设备';

  @override
  String get linkKicked => '配对已失效（设备可能被重置或被其他手机绑定）：在「录音设备」页重新添加';

  @override
  String linkElsewhere(Object name) {
    return '$name 正连着其他手机';
  }

  @override
  String linkBluetoothNotOn(Object s) {
    return '蓝牙未打开，$s 秒后重试';
  }

  @override
  String linkScanFailed(Object err, Object s) {
    return '扫描失败 $err，$s 秒后重试';
  }

  @override
  String linkConnectFailed(Object s) {
    return '连接失败，$s 秒后重试';
  }

  @override
  String get linkAway => '录音设备不在附近，它在离线录音，回来后自动补传';

  @override
  String linkAwaySince(Object time) {
    return '录音设备不在附近，它在离线录音（最后连接 $time），回来后自动补传';
  }

  @override
  String get linkConnecting => '正在连接录音设备';

  @override
  String linkStalePairing(Object name) {
    return '这台 iPhone 还留着与 $name 的旧配对：到 设置 › 蓝牙 › $name › 忽略此设备，再回来（30 秒后自动重试）';
  }

  @override
  String get linkMtu => '正在连接…';

  @override
  String get linkPairing => '正在配对';

  @override
  String get linkPairingDialog => '正在配对：在弹出的对话框里点「配对」';

  @override
  String get linkEncrypting => '正在建立加密连接';

  @override
  String get linkPairingFailed => '配对没有完成，30 秒后重试';

  @override
  String get linkServices => '读取设备服务';

  @override
  String get linkClock => '给设备对时';

  @override
  String get linkStatus => '读取设备状态';

  @override
  String get linkJoining => '正在接上实时';

  @override
  String get linkConnected => '已连接 · 实时上传';

  @override
  String get linkBeanIdle => '录音豆已连上 · 没在录音';

  @override
  String get linkBeanWifi => 'Wi-Fi 快传中';

  @override
  String get beanVendorBound => '已绑定厂商 App';

  @override
  String get beanVendorNotBound => '未绑定厂商 App';

  @override
  String get beanControls => '录音豆控制';

  @override
  String get beanStop => '停止录音';

  @override
  String get beanPauseHint => '暂停到时自动继续。停止录音后开始补传，不会自动开录。';

  @override
  String get beanNeedsLink => '连上录音豆后才能控制录音。';

  @override
  String get beanStorageTile => '读不到';

  @override
  String get beanNoStorage => '录音豆读不到自己的存储，现在录不了音。断开后重连，或放进充电仓充一会儿再试。';

  @override
  String get beanControlFailed => '未确认操作成功，请查看录音豆状态后再试。';

  @override
  String get beanRecorderHelp =>
      '用下方按钮或录音豆按键控制录音。连接、重连和 Wi‑Fi 快传结束都不改变录音状态。停止只结束录音，蓝牙保持连接，旧录音自动补传。暂停到时自动继续，期间点停止会取消计时。服务端收全的文件会从豆子上删掉。';

  @override
  String get beanFetching => '正在取回录音豆里的录音';

  @override
  String get beanSyncHelp => '只取这台手机还没有的部分';

  @override
  String get beanWifi => 'Wi‑Fi 快传';

  @override
  String get beanWifiSub => '停录后可用，期间留在这个页面';

  @override
  String get beanWifiRecording => '录音豆正在录音，先停止录音，再点 Wi‑Fi 快传';

  @override
  String get beanWifiPhoneOff => '手机 Wi‑Fi 没开：打开后再点一次 Wi‑Fi 快传';

  @override
  String get beanWifiAsked => '已请求 Wi‑Fi 快传，当前传输停下后开始';

  @override
  String get beanWifiAskedVpn => '已请求 Wi‑Fi 快传。检测到 VPN，快传可能失败，可临时关闭';

  @override
  String get beanWifiPermission => 'Wi‑Fi 快传要「附近的设备」权限：允许后再点一次（拒绝过的话到系统设置里打开）';

  @override
  String beanWifiLowBattery(Object battery) {
    return '上次 Wi‑Fi 快传没开始：豆子电量 $battery%，低于 30% 时它不开热点；充到 30% 以上再点';
  }

  @override
  String get beanWifiGone => '上次 Wi‑Fi 快传没开始：录音豆断开了；连回来后再点一次';

  @override
  String get beanWifiNoHotspot => '上次 Wi‑Fi 快传没成：没等到豆子的热点，已接着用蓝牙';

  @override
  String get beanWifiNoBle =>
      '上次 Wi‑Fi 快传停在等蓝牙：豆子 3 分钟没连回来。请把豆子放到手机旁并确认它开着；另一台手机连着它的话，先关掉那台的蓝牙。连回后会接着用蓝牙同步';

  @override
  String get beanWifiDenied => '上次 Wi‑Fi 快传没成：手机问要不要加入豆子的网络时点了取消';

  @override
  String get beanWifiUnavailable =>
      '上次 Wi‑Fi 快传没成：手机问要不要加入豆子的网络时点了取消，或没找到豆子的热点；已回到蓝牙，可以再点一次';

  @override
  String get beanWifiBackground => '上次 Wi‑Fi 快传没成：App 不在前台，手机不让加入热点；快传期间留在这个页面';

  @override
  String get beanWifiLeft => 'App 进入后台，快传已结束。蓝牙连回后照常补传，需要快传可再点一次。';

  @override
  String get beanWifiNoJoin => '上次 Wi‑Fi 快传没成：手机试了 4 次都没连上豆子的热点，已回到蓝牙，可以再点一次';

  @override
  String get beanWifiJoinLate =>
      '上次 Wi‑Fi 快传没成：系统问要不要加入时点晚了，豆子换了 3 次新热点也没加入；已回到蓝牙。再点一次，弹框出来就马上点「加入」';

  @override
  String get beanWifiNoAsk =>
      '上次 Wi‑Fi 快传没成：iPhone 没问要不要加入，也没连上豆子的热点；已回到蓝牙。到设置 → Wi‑Fi 里关掉再打开，再点一次';

  @override
  String get beanWifiNoSocket =>
      '上次 Wi‑Fi 快传没成：手机连上了豆子的热点，但连不上豆子；开着 VPN 的话先关掉再试';

  @override
  String get beanWifiNoAnswer => '上次 Wi‑Fi 快传没成：豆子没回应传输请求，已回到蓝牙';

  @override
  String get beanWifiBusy => '上次 Wi‑Fi 快传没成：豆子一直说在忙，没开始传，已回到蓝牙';

  @override
  String get beanWifiNoUnits => '上次 Wi‑Fi 快传没成：豆子应了传输请求，但 30 s 没发来录音，已回到蓝牙';

  @override
  String get beanWifiJoinTimeout => '上次 Wi‑Fi 快传没成：连接录音豆热点超时，已回到蓝牙';

  @override
  String beanWifiFailed(Object detail) {
    return '上次 Wi‑Fi 快传没成（$detail），已回到蓝牙';
  }

  @override
  String get wifiStepAsked => '正在准备 Wi‑Fi 快传，加入热点前请先别离开 App…';

  @override
  String get wifiStepAndroidPrompt => '正在连接录音豆的 Wi‑Fi，请留在 App 里，系统弹窗一出现就点「连接」。';

  @override
  String wifiStepAndroidReopen(Object n, Object total) {
    return '正在重开热点（第 $n/$total 次），系统弹窗一出现就点「连接」。';
  }

  @override
  String get wifiStepHotspot => '正在让录音豆开热点，加入前请先别离开 App…';

  @override
  String get wifiStepJoin => '正在加入录音豆的 Wi‑Fi（请在系统弹窗点加入，先别离开 App）…';

  @override
  String wifiStepJoinAgain(Object n) {
    return '正在加入录音豆的 Wi‑Fi，请先别离开 App…（第 $n 次）';
  }

  @override
  String get wifiStepSocket => '正在连接录音豆…';

  @override
  String wifiStepSocketAgain(Object n) {
    return '正在连接录音豆…（第 $n 次）';
  }

  @override
  String get wifiStepTransfer => '正在传输';

  @override
  String get wifiStepBack => '正在连回蓝牙…';

  @override
  String wifiStepReopen(Object n, Object total) {
    return '正在让录音豆换个新热点（第 $n/$total 次），系统问要不要加入时请马上点「加入」…';
  }

  @override
  String wifiStepReopened(Object n) {
    return '第 $n 次重开';
  }

  @override
  String wifiStepOf(Object n, Object total) {
    return '第 $n/$total 步';
  }

  @override
  String wifiEndAll(Object audio, Object took) {
    return '传完了：$audio录音，用时 $took';
  }

  @override
  String wifiEndPart(Object audio, Object took) {
    return '停在半路：取回 $audio录音，用时 $took；剩下的由蓝牙接着取';
  }

  @override
  String wifiEndReopens(Object n, Object audio, Object took) {
    return '热点重开了 $n 次：Wi‑Fi 传了 $audio录音，用时 $took；剩下的改用蓝牙';
  }

  @override
  String get wifiEndNone => '录音都在手机上了，不用快传';

  @override
  String get wifiEndFail => 'Wi‑Fi 快传没成，已回到蓝牙';

  @override
  String get beanRemoveAfterSync => '正在取回录音豆里的录音，取完再移除';

  @override
  String linkError(Object detail) {
    return '录音设备出错：$detail';
  }

  @override
  String lastSynced(Object time, Object kb) {
    return '$time 补传录音设备的录音 $kb KB';
  }

  @override
  String get noteRejected => '服务端无法解码，已在手机上单独保留';

  @override
  String noteUploadFailed(Object detail) {
    return '上传失败 $detail';
  }

  @override
  String get noteUploadRefused =>
      '服务器暂时拒绝了上传，已暂停；未上传的录音仍保存在手机上。检查服务器地址并保存后立即重试';

  @override
  String get noteUploadForbidden => '当前账号没有上传权限，上传已暂停；未上传的录音仍保存在手机上';

  @override
  String get noteUploadUnauthorized => '上传已暂停，未上传的录音仍保存在手机上。请重新登录原账号后继续上传。';

  @override
  String get noteUploadUnauthorizedManaged =>
      '上传已暂停，未上传的录音仍保存在手机上。请重新登录原账号后继续上传。';

  @override
  String get reSignInAction => '重新登录';

  @override
  String get viewPendingAction => '查看待传';

  @override
  String get identityChangedBanner =>
      '当前连接的服务器账号发生变化，上传已暂停，未上传的录音仍保存在手机上。请重新登录确认';

  @override
  String get reSignInInvalidCredential => '登录验证未通过，请重新扫码或核对连接信息；未上传的录音仍保存在手机上';

  @override
  String get reSignInForbidden => '这个账号没有上传权限，当前连接未更改；未上传的录音仍保存在手机上';

  @override
  String get reSignInRetryLater => '暂时无法验证登录，请稍后重试；未上传的录音仍保存在手机上';

  @override
  String noteEndFailed(Object detail) {
    return '结束信号失败 $detail';
  }

  @override
  String noteArchiveFailed(Object detail) {
    return '归档失败 $detail';
  }

  @override
  String noteKilled(Object count) {
    return '上次录音被系统终止，未传的 $count 块正在补传，需要手动重新开始';
  }

  @override
  String micInterrupted(Object time) {
    return '$time 起被系统中断，等待恢复';
  }

  @override
  String micRouteFailed(Object time, Object detail) {
    return '$time 起没有录音：切换输入后恢复失败（$detail），回到前台时重试';
  }

  @override
  String micResumeFailed(Object time, Object detail) {
    return '$time 起没有录音：中断后恢复失败（$detail），回到前台时重试';
  }

  @override
  String get dfuPreparing => '准备升级';

  @override
  String get dfuRebooting => '录音设备重启进入升级模式';

  @override
  String get dfuStarting => '开始升级';

  @override
  String dfuProgress(Object pct, Object kbps) {
    return '升级中 $pct% · $kbps KB/s';
  }

  @override
  String get dfuDone => '升级完成，录音设备已重启';

  @override
  String get dfuAborted => '升级已取消';

  @override
  String dfuFailed(Object why) {
    return '升级失败：$why（录音设备还在就再试一次，不见了就请连接电脑按官网教程通过 USB 恢复）';
  }

  @override
  String get dfuNoBluetooth => '蓝牙不可用';

  @override
  String get dfuUnknown => '这台 iPhone 不认识录音设备';

  @override
  String get dfuNoConnect => '连不上录音设备';

  @override
  String get dfuNoService => '录音设备上没有升级服务';

  @override
  String get dfuNoReboot => '录音设备没有重启';

  @override
  String dfuRefused(Object detail) {
    return '录音设备拒绝进入升级模式（$detail）';
  }

  @override
  String get dfuDropped => '录音设备断开了';

  @override
  String get dfuNoBootloader => '录音设备没有进入升级模式';

  @override
  String get errPermission => '允许蓝牙权限后再点开始';

  @override
  String get errNotStarted => '先开始录音，连上录音设备';

  @override
  String get errNotConnected => '录音设备没连上';

  @override
  String errListen(Object detail) {
    return '没法播放：$detail';
  }

  @override
  String get errUpdating => '正在升级';

  @override
  String get errLinked => '录音设备的连接还没断开，稍后再试';

  @override
  String get errNoModel => '还没连上过录音设备，不知道它的型号';

  @override
  String errModel(Object want, Object model) {
    return '这个固件是 $want 的，录音设备是 $model，不能刷';
  }

  @override
  String errSame(Object version) {
    return '录音设备已经是 $version，不用再升级';
  }

  @override
  String errLowBattery(Object battery, Object min) {
    return '录音设备电量过低（现在 $battery%），需至少 $min%（3.65 V）或充电后再升级';
  }

  @override
  String errLowBatteryMv(Object volts, Object minVolts) {
    return '录音设备电压过低（现在 $volts V），需至少 $minVolts V 或充电后再升级';
  }

  @override
  String errLowBatteryUnknown(Object min) {
    return '录音设备电量过低，需至少 $min%（3.65 V）或充电后再升级';
  }

  @override
  String get errSha256 => '固件下载不完整，再试一次';

  @override
  String get errTransportMismatch => '当前固件包不适用于这台设备，请刷新后重试';

  @override
  String errZip(Object detail) {
    return '固件包打不开：$detail';
  }

  @override
  String beanBehind(Object time) {
    return '豆子上还有 $time没传到手机';
  }

  @override
  String get beanHeldLive => '实时页开着，关掉后自动补';

  @override
  String get beanHeldRecording => '豆子停录后补';

  @override
  String get beanStuck => '有文件读不出来，明天再试';

  @override
  String beanEta(Object time) {
    return '补完约 $time';
  }

  @override
  String get consentTitle => '欢迎使用 AllDayRec';

  @override
  String get consentOpenSource => '免费开源的非商业项目，没有广告，代码公开可查。';

  @override
  String get consentNoCollection => '开发者不收集你的录音、文字和使用数据。';

  @override
  String get setupMachine => '准备一台能运行 Docker 的机器，家里的电脑、NAS 或云服务器都可以。';

  @override
  String get setupKey =>
      '照着教程搭建，大约 15 分钟。教程用阿里云百炼做转写和总结，需要你自己的 API key，费用由阿里云收取。';

  @override
  String get viewSource => '免费开源 · 查看源码';

  @override
  String get consentServer => '使用前需要一台自己的服务器，录音和运行日志只发到你连接的服务器。';

  @override
  String get consentEngines => '服务器可能使用第三方服务转写音频、分析文本。';

  @override
  String get consentBackground => '录音会在后台和锁屏时继续，直到手动停止。';

  @override
  String get consentPeople => '录音前，请先告知在场人员。';

  @override
  String get consentAgree => '同意并继续';

  @override
  String get privacyPolicy => '隐私政策';

  @override
  String get privacyPolicyUrl =>
      'https://alldayrec.suyiiyii.top/reference/app-privacy.html';

  @override
  String get micDisclosureTitle => '麦克风权限';

  @override
  String get micDisclosureBody =>
      'AllDayRec 使用麦克风录音。录音会在后台和锁屏时继续，直到手动停止。音频仅发送至你连接的服务器。';

  @override
  String get micDisclosureGo => '继续';

  @override
  String get notNow => '暂不';

  @override
  String debugBanner(String token, int port, String until) {
    return '调试中 · 口令 $token · 端口 $port · $until 自动关闭';
  }

  @override
  String get debugStop => '关闭';

  @override
  String get debugTitle => '打开调试接口？';

  @override
  String debugBody(int hours) {
    return '电脑经 USB 连着这台手机时，电脑上的 Agent 可以操控 App 和录音豆：读文件、开关热点、开始和停止录音、删豆子上的文件、解除绑定。只在这台手机本机上监听，要用屏幕上显示的口令；$hours 小时后自动关闭。';
  }

  @override
  String get debugTurnOn => '打开';

  @override
  String audioGenerating(Object seconds) {
    return '服务器正在生成音频…（已等 $seconds 秒）';
  }

  @override
  String audioDownloadingTotal(Object mb, Object total, Object pct) {
    return '下载中 $mb / $total MB（$pct%）';
  }

  @override
  String audioDownloadingOnly(Object mb) {
    return '下载中 $mb MB';
  }

  @override
  String get audioTooLong => '对话太长，超过 3 小时的不能导出音频';

  @override
  String get audioFailed => '没能导出音频，稍后再试';

  @override
  String get findRecorders => '查找附近其他设备';

  @override
  String get findNearbyRecorders => '查找附近设备';

  @override
  String get findRecordersSub => '列出附近设备，点响定位并设置别名';

  @override
  String get findRecordersHelp =>
      '列出附近扫描到的LR录音豆。当前已连接或未绑定的设备可点「响一下」蜂鸣并红绿爆闪；已被他人绑定的设备不能从外部点响。支持设置别名方便区分。';

  @override
  String get findBoundOther => '已被其他设备绑定，无法点响';

  @override
  String get findBoundDisconnected => '当前未连接，连上本机后可点响';

  @override
  String get findRing => '响一下';

  @override
  String get findStop => '停止';

  @override
  String findRinging(int seconds) {
    return '响铃中 ${seconds}s';
  }

  @override
  String get findConnecting => '触发中…';

  @override
  String get findCurrentBound => '当前绑定';

  @override
  String get findConnectedHere => '当前已连接';

  @override
  String get findRecorderAction => '让设备响一下';

  @override
  String get findRecorderSub => '蜂鸣并红绿爆闪，按豆子按键也可立即静音';

  @override
  String get aliasEdit => '设置别名';

  @override
  String get aliasHint => '例如：04号-黑色自用（留空则清除）';

  @override
  String get aliasClear => '清除';

  @override
  String get aliasSaved => '已更新别名';

  @override
  String get errFindUnsupported => '这台设备的固件暂不支持响铃，请先升级固件';

  @override
  String get errFindNotFound => '附近未找到该设备，请靠近后重试';

  @override
  String get errFindConnectFailed => '无法连接该设备，可能已连着其他手机或距离较远';

  @override
  String get errFindTimeout => '连接超时，请靠近设备后重试';

  @override
  String get errFindWriteFailed => '发送指令失败，请重试';

  @override
  String get errFindBluetoothOff => '请先打开手机蓝牙';

  @override
  String get beanBleSlowTitle => '当前蓝牙传输较慢';

  @override
  String get beanBleSlowBody =>
      '常见于 Apple Watch 或无线 CarPlay 同时连接。可尝试将 Apple Watch 开飞行模式 10 秒后关闭，或改用有线 CarPlay。';

  @override
  String get beanBleSlowRecordingTip => '停录后可用 Wi‑Fi 快传补齐积压。';

  @override
  String get beanBleSlowWifiCta => 'Wi‑Fi 快传';

  @override
  String get beanBleSlowDismiss => '知道了';

  @override
  String get retry => '重试';

  @override
  String get beanBleSlowReconnectCta => '尝试重新连接';

  @override
  String beanBleSlowReconnectCooldown(int seconds) {
    return '重新连接（${seconds}s）';
  }

  @override
  String get beanBleSlowReconnectAsked => '已断开蓝牙，约 15–25 秒后重新连接';

  @override
  String get beanBleSlowReconnectCooldownTip => '刚尝试过重新连接，请稍等约 1 分钟后再试';

  @override
  String get beanBleSlowReconnectBusy => '当前正在快传或升级固件，暂不重新连接';

  @override
  String get beanBleSlowReconnectNotConnected => '录音豆当前未连接，无需重新连接';

  @override
  String get micResumingTitle => '正在恢复手机麦克风录音…';

  @override
  String get micResumingBody => '正在自动重新激活麦克风，请稍候。';

  @override
  String get micInterruptedBannerTitle => '录音已被打断暂停';

  @override
  String get micKilledBannerTitle => '上次录音被系统中断';

  @override
  String get micKilledBody => 'App 在后台被系统回收，未能自动恢复录音，点击即可一键续录。';

  @override
  String get micKilledPermissionBody => '重新打开 App 后未能自动续录，请确认麦克风权限后点击续录。';

  @override
  String get micResumeNow => '一键续录';

  @override
  String get audioRetentionTitle => '原音留存策略';

  @override
  String get audioRetentionSub => '控制原始录音在服务器上的保留时长，不影响文字转写与摘要。';

  @override
  String get audioRetentionForever => '永久';

  @override
  String audioRetentionDays(int days) {
    return '$days 天';
  }

  @override
  String get audioRetentionZero => '0 天（不留原音）';

  @override
  String get audioRetentionSaved => '已更新原音留存策略';

  @override
  String get audioRetentionFailed => '更新原音留存策略失败，请稍后重试';

  @override
  String get clearVoiceprintsTitle => '清除声纹库';

  @override
  String get clearVoiceprintsSub => '删除所有已学习的说话人声音特征和声音样本；人物档案、联系人与文字转写会完整保留。';

  @override
  String get clearVoiceprintsConfirmTitle => '清除全部声纹？';

  @override
  String get clearVoiceprintsConfirmBody =>
      '将立即永久删除当前账号下所有已学习的说话人声音特征和声音样本，无法撤销。人物档案、联系人姓名、历史转写与摘要均会完整保留。';

  @override
  String get clearVoiceprintsAction => '确认清除';

  @override
  String get clearVoiceprintsDone => '声纹库已清空';

  @override
  String get clearVoiceprintsFailed => '清除声纹失败，请稍后重试';

  @override
  String get switchToManagedAccount => '切换到托管账号';

  @override
  String get switchToSelfHosted => '切换到自托管服务器';

  @override
  String get account => '账号';

  @override
  String get modeManaged => '托管账号';

  @override
  String get modeSelfHosted => '自托管服务器';

  @override
  String get connectionMode => '连接方式';

  @override
  String get signOut => '退出登录';

  @override
  String get signOutConfirmTitle => '退出当前连接？';

  @override
  String get signOutConfirmBody => '正在进行的录音会停止。还没上传的录音留在这台手机上，重新连接同一账号后继续上传。';

  @override
  String get signOutFailed => '没能退出，请稍后重试';

  @override
  String get groupGeneral => '通用';

  @override
  String get dataUnavailable => '留存或声纹设置暂时读不到：服务器连不上，或版本较旧。';

  @override
  String get settingNotSaved => '没能保存，已恢复原来的设置，请重试';

  @override
  String get retryLanguage => '无法读取语言，点此重试';

  @override
  String get advanced => '高级';

  @override
  String get processingProgress => '处理进度';

  @override
  String get pageLanguage => '网页与 AI 摘要语言';

  @override
  String get pageLanguageHelp => '仅更改网页和 AI 摘要的语言，App 原生界面跟随系统。';

  @override
  String get settingsSub => '录音、摘要与 AI、隐私、关于';

  @override
  String get myContent => '我的内容';

  @override
  String get todos => '待办';

  @override
  String get savedAndMemory => '收藏与记忆';

  @override
  String get shortcutConnect => '请先连接所选录音设备。未启用手机麦克风。';

  @override
  String get shortcutBoard => '这台设备不支持从应用停止录音，请在设备上操作。';

  @override
  String get shortcutUnavailable => '暂时无法控制录音，请检查所选录音来源后重试。';

  @override
  String get incomingPartial => '部分音频未能保存，请从原应用重新分享。其余音频已保存在本机，连接服务器后可导入。';

  @override
  String previousAudio(int count) {
    return '有 $count 条待导入音频属于之前的连接';
  }

  @override
  String get transferAudio => '转入当前连接';

  @override
  String transferConfirm(int count) {
    return '将这 $count 条音频转入当前账号？转入后将显示文件名，不会自动上传。导入前请检查是否已上传过。';
  }

  @override
  String get transferFailed => '部分音频未能转入，请重新打开待导入列表后重试。';

  @override
  String get shortcutForeground => '请回到应用前台，再试一次开始录音。';

  @override
  String get incomingFailed => '有音频未能保存，请从原应用重新分享。';

  @override
  String get incomingSaved => '分享的音频已保存在本机，连接服务器后可导入。';

  @override
  String get pendingAudio => '待导入音频';

  @override
  String get audioStart => '录音开始时间';

  @override
  String get importFailed => '导入失败，音频仍保存在本机。请检查网络或文件格式后重试。';

  @override
  String get audioImported => '已导入';

  @override
  String get importToAccount => '导入当前账号';

  @override
  String get removeCopy => '移除本机副本';

  @override
  String get removeCopyConfirm => '移除本机的待导入副本？原应用中的文件会保留。';

  @override
  String get importRecordings => '导入录音';

  @override
  String get summariesAndAi => '摘要与 AI';

  @override
  String get privacyAndData => '隐私与数据';

  @override
  String get terms => '热词和术语';

  @override
  String get termsSub => '人名、公司、产品，转写和摘要照这里写';

  @override
  String get connectAi => '接入 AI';

  @override
  String get connectAiSub => 'ChatGPT、Claude Code 等';

  @override
  String get phoneRecording => '手机录音参数';

  @override
  String get phoneRecordingSub => '设备名、录音分段时长';

  @override
  String get otherDevices => '其他设备与日志';

  @override
  String get otherDevicesSub => '以前用过的设备、电量和日志';

  @override
  String get termsOfService => '服务条款';

  @override
  String get openAppStore => '前往 App Store';

  @override
  String get openPlayStore => '前往 Google Play';

  @override
  String get openFdroid => '前往 F-Droid';

  @override
  String get storeOpenFailed => '打不开应用商店，请在商店里搜索 AllDayRec';

  @override
  String get versionAndLicenses => '版本与开源许可';

  @override
  String get close => '关闭';

  @override
  String helpFor(Object title) {
    return '$title说明';
  }

  @override
  String get howItRecords => '录音方式';

  @override
  String get recorderUnboundShort => '绑定后开始录音，现在用的是手机麦克风';

  @override
  String get kickedShort =>
      '配对已失效（设备可能被重置或被其他手机绑定）。重新添加即可恢复连接；若被其他手机绑定，原手机会断开。';

  @override
  String get pauseHelp => '暂停期间不录音，之后也补不回来。到时自动继续，也可以提前继续。暂停和继续都要录音设备连着手机。';

  @override
  String get batteryHelp => '录音设备连着手机时才显示电量；有电压读数时一并显示。「充电异常」表示插着电源，但电池没在充电。';

  @override
  String get cardHelp => '手机不在旁边时，录音先存在录音设备里，连回后自动补传。卡片上的进度条是剩余空间。';

  @override
  String cardSize(Object free, Object total) {
    return '容量：可用 $free，共 $total';
  }

  @override
  String offlineHours(Object hours) {
    return '约 $hours 小时';
  }

  @override
  String offlineMinutes(Object minutes) {
    return '约 $minutes 分钟';
  }

  @override
  String get offlineUnder10 => '不足 10 分钟';

  @override
  String get offlineLeft => '离线可录';

  @override
  String offlineHelp(Object time) {
    return '离线可录$time。这是按连续录音时实测的最高用量估算的，并向下取整；安静时用得慢，实际时长随说话多少变化。存满后会覆盖最早的录音。';
  }

  @override
  String get cardBusyHelp => '存储卡暂不可用，请先在电脑上推出并拔掉 USB 线，稍后自动恢复；实时上传照常';

  @override
  String get cardNoneHelp => '没插卡或没插好：只能实时上传，手机不在旁边时录不下来';

  @override
  String get cardErrorHelp => '重插或换一张卡；实时上传照常';

  @override
  String get cardBlankHelp =>
      '卡上没有录音设备能用的 FAT32 或 exFAT 文件系统（全新的空白卡，或者 ext4、NTFS 的卡），下面可以格式化；在那之前只能实时上传';

  @override
  String get cardForeignHelp =>
      '卡上有分区或文件系统，录音设备却用不了（比如在 Mac 上抹成了 GUID 分区表，或者文件系统坏了），卡上可能还有内容。请把卡接到电脑上，先备份，再格式化成 FAT32 或 exFAT（用 MBR 分区方案，或者不分区）；在那之前只能实时上传';

  @override
  String get syncHelp =>
      '录音设备连上手机后，在后台自动取回它离线录下的音频，不耽误实时上传。补完前，服务端定稿先停在积压处，初稿和实时分析照常。';

  @override
  String get beanSyncMore => '取回录音豆录下而这台手机还没有的部分：正在录的文件边录边补，已经录完的文件在豆子停录后补传。';

  @override
  String get manageHelp => '「让设备响一下」会让它蜂鸣并红绿闪灯，按一下它的按键就静音。别名只存在这台手机上。';

  @override
  String get beanWifiHelp =>
      '录音豆没在录音时可用：让它开热点，手机连上去快速取回还没有的录音，取完回到蓝牙。手机会问要不要加入它的网络；期间留在这个页面';

  @override
  String get diagnostics => '设备诊断';

  @override
  String get diagnosticsSub => '实时监听，排查底噪和断流';

  @override
  String get diagnosticsHelp =>
      '录音设备的声音直接在手机上播放，不经服务器，慢约半秒。建议戴耳机，外放会被麦克风收回去。收起这一栏、离开这个页面或离开 App，都会自动关闭。';

  @override
  String get listenColumns =>
      '每秒一行。电平、哼声（50 Hz 及谐波）：dBFS；全0：连续 10 ms 以上全是 0 的毫秒数（麦克风没数据）；满幅：削顶的样本数；丢失：蓝牙丢掉的毫秒数；延迟：从录音设备的麦克风到手机输出的毫秒数';

  @override
  String get widgetBeanNotConnected => '录音豆未连接，无法开始或停止录音（未切回手机麦克风）';

  @override
  String get widgetRecorderNotConnected => '录音设备未连接，请靠近设备后重试';

  @override
  String get widgetNoRecorderBound => '尚未绑定录音设备，请先在「录音设备」页添加';

  @override
  String repairAvailableTitle(Object name) {
    return '发现可重新配对的 $name';
  }

  @override
  String get repairAvailableBody =>
      '检测到这台录音设备已重置配对。点一下直接重新配对，无需进系统蓝牙设置，已有录音记录不受影响。';

  @override
  String get repairAction => '一键重新配对';

  @override
  String get repairInProgress => '正在发起配对…';

  @override
  String get errRepairNotFound => '附近已找不到待重新配对的录音设备，请靠近后重试';

  @override
  String deviceLimitReached(Object max) {
    return '最多同时添加 $max 台录音设备，请先移除一台再添加';
  }

  @override
  String deviceLimitBanner(Object count, Object max) {
    return '已添加 $count/$max 台录音设备（已达上限）';
  }

  @override
  String deviceListHeader(Object count, Object max) {
    return '已添加的设备（$count/$max）';
  }

  @override
  String get alreadyAdded => '已添加';

  @override
  String get deviceDisabled => '已关闭';

  @override
  String get deviceEnableSwitch => '连接这台设备';

  @override
  String get beanWifiOtherBusy => '另一台录音设备正在 Wi‑Fi 快传，请等它传完再试';

  @override
  String multiSourcesRecording(Object count) {
    return '$count 个设备正在录音';
  }

  @override
  String activeSourcesCount(Object count) {
    return '$count 个在录';
  }

  @override
  String get phoneMicToggleSub => '可与录音设备同时开启，互不影响';
}
