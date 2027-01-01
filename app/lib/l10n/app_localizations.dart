import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_zh.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations)!;
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('zh'),
  ];

  /// No description provided for @tabTimeline.
  ///
  /// In zh, this message translates to:
  /// **'时间线'**
  String get tabTimeline;

  /// No description provided for @tabLive.
  ///
  /// In zh, this message translates to:
  /// **'实时'**
  String get tabLive;

  /// No description provided for @tabPeople.
  ///
  /// In zh, this message translates to:
  /// **'人物'**
  String get tabPeople;

  /// No description provided for @interfaceTitle.
  ///
  /// In zh, this message translates to:
  /// **'界面'**
  String get interfaceTitle;

  /// No description provided for @appInterface.
  ///
  /// In zh, this message translates to:
  /// **'App 界面'**
  String get appInterface;

  /// No description provided for @webInterface.
  ///
  /// In zh, this message translates to:
  /// **'网页界面'**
  String get webInterface;

  /// No description provided for @webUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'此版本或服务器暂不支持网页界面'**
  String get webUnavailable;

  /// No description provided for @backToApp.
  ///
  /// In zh, this message translates to:
  /// **'返回 App 界面'**
  String get backToApp;

  /// No description provided for @webLoadFailed.
  ///
  /// In zh, this message translates to:
  /// **'网页加载失败，已返回 App 界面'**
  String get webLoadFailed;

  /// No description provided for @webTimeout.
  ///
  /// In zh, this message translates to:
  /// **'网页超时或没有内容，已返回 App 界面'**
  String get webTimeout;

  /// No description provided for @webOutOfScope.
  ///
  /// In zh, this message translates to:
  /// **'网页超出服务器范围，已返回 App 界面'**
  String get webOutOfScope;

  /// No description provided for @tabMe.
  ///
  /// In zh, this message translates to:
  /// **'我的'**
  String get tabMe;

  /// No description provided for @savedNextRecording.
  ///
  /// In zh, this message translates to:
  /// **'已保存，下次开始录音时生效'**
  String get savedNextRecording;

  /// No description provided for @saved.
  ///
  /// In zh, this message translates to:
  /// **'已保存'**
  String get saved;

  /// No description provided for @noMicPermission.
  ///
  /// In zh, this message translates to:
  /// **'没有麦克风权限'**
  String get noMicPermission;

  /// No description provided for @cannotStartRecording.
  ///
  /// In zh, this message translates to:
  /// **'无法开始录音 {message}'**
  String cannotStartRecording(Object message);

  /// No description provided for @refresh.
  ///
  /// In zh, this message translates to:
  /// **'刷新'**
  String get refresh;

  /// No description provided for @settings.
  ///
  /// In zh, this message translates to:
  /// **'设置'**
  String get settings;

  /// No description provided for @recorder.
  ///
  /// In zh, this message translates to:
  /// **'录音设备'**
  String get recorder;

  /// No description provided for @notSignedIn.
  ///
  /// In zh, this message translates to:
  /// **'还没登录'**
  String get notSignedIn;

  /// No description provided for @upload.
  ///
  /// In zh, this message translates to:
  /// **'上传与处理'**
  String get upload;

  /// No description provided for @about.
  ///
  /// In zh, this message translates to:
  /// **'关于'**
  String get about;

  /// No description provided for @catchingUp.
  ///
  /// In zh, this message translates to:
  /// **'补传中'**
  String get catchingUp;

  /// No description provided for @notConnected.
  ///
  /// In zh, this message translates to:
  /// **'未连接'**
  String get notConnected;

  /// No description provided for @connected.
  ///
  /// In zh, this message translates to:
  /// **'已连接'**
  String get connected;

  /// No description provided for @stopping.
  ///
  /// In zh, this message translates to:
  /// **'停止中'**
  String get stopping;

  /// No description provided for @notRecording.
  ///
  /// In zh, this message translates to:
  /// **'未在录音'**
  String get notRecording;

  /// No description provided for @statePaused.
  ///
  /// In zh, this message translates to:
  /// **'已暂停 · {minutes} 分钟后继续'**
  String statePaused(Object minutes);

  /// No description provided for @stateCatchingUp.
  ///
  /// In zh, this message translates to:
  /// **'补传中 · 还剩约 {time}'**
  String stateCatchingUp(Object time);

  /// No description provided for @stateAway.
  ///
  /// In zh, this message translates to:
  /// **'录音设备不在附近'**
  String get stateAway;

  /// No description provided for @stateAwaySince.
  ///
  /// In zh, this message translates to:
  /// **'录音设备不在附近 · 上次 {time} 在线'**
  String stateAwaySince(Object time);

  /// No description provided for @statePausedAway.
  ///
  /// In zh, this message translates to:
  /// **'已暂停 · 不在附近'**
  String get statePausedAway;

  /// No description provided for @statePausedAwaySince.
  ///
  /// In zh, this message translates to:
  /// **'已暂停 · 不在附近（上次 {time} 在线）'**
  String statePausedAwaySince(Object time);

  /// No description provided for @awayHelp.
  ///
  /// In zh, this message translates to:
  /// **'它照常录到自己的卡里，回到手机附近后自动补传'**
  String get awayHelp;

  /// No description provided for @phoneMic.
  ///
  /// In zh, this message translates to:
  /// **'手机麦克风'**
  String get phoneMic;

  /// No description provided for @backlog.
  ///
  /// In zh, this message translates to:
  /// **'待补传'**
  String get backlog;

  /// No description provided for @allSynced.
  ///
  /// In zh, this message translates to:
  /// **'已同步'**
  String get allSynced;

  /// No description provided for @aboutTime.
  ///
  /// In zh, this message translates to:
  /// **'约 {time}'**
  String aboutTime(Object time);

  /// No description provided for @signal.
  ///
  /// In zh, this message translates to:
  /// **'信号'**
  String get signal;

  /// No description provided for @signalStrong.
  ///
  /// In zh, this message translates to:
  /// **'强'**
  String get signalStrong;

  /// No description provided for @signalFair.
  ///
  /// In zh, this message translates to:
  /// **'中'**
  String get signalFair;

  /// No description provided for @signalWeak.
  ///
  /// In zh, this message translates to:
  /// **'弱'**
  String get signalWeak;

  /// No description provided for @deviceDetails.
  ///
  /// In zh, this message translates to:
  /// **'设备详情'**
  String get deviceDetails;

  /// No description provided for @starting.
  ///
  /// In zh, this message translates to:
  /// **'正在启动'**
  String get starting;

  /// No description provided for @piecesPending.
  ///
  /// In zh, this message translates to:
  /// **'待传 {count} 块'**
  String piecesPending(Object count);

  /// No description provided for @waitingLastPieces.
  ///
  /// In zh, this message translates to:
  /// **'等最后 {count} 块传完'**
  String waitingLastPieces(Object count);

  /// No description provided for @uploadingLeftover.
  ///
  /// In zh, this message translates to:
  /// **'正在补传 {count} 块'**
  String uploadingLeftover(Object count);

  /// No description provided for @recordingError.
  ///
  /// In zh, this message translates to:
  /// **'录音错误 {error}'**
  String recordingError(Object error);

  /// No description provided for @interruptedRecovered.
  ///
  /// In zh, this message translates to:
  /// **'{time} 被系统中断过，已恢复'**
  String interruptedRecovered(Object time);

  /// No description provided for @stop.
  ///
  /// In zh, this message translates to:
  /// **'停止'**
  String get stop;

  /// No description provided for @startRecording.
  ///
  /// In zh, this message translates to:
  /// **'开始录音'**
  String get startRecording;

  /// No description provided for @emptyNotSignedIn.
  ///
  /// In zh, this message translates to:
  /// **'扫码登录或填好 Token 后显示'**
  String get emptyNotSignedIn;

  /// No description provided for @goToSettings.
  ///
  /// In zh, this message translates to:
  /// **'去设置'**
  String get goToSettings;

  /// No description provided for @pageLoadFailed.
  ///
  /// In zh, this message translates to:
  /// **'加载失败，点重试'**
  String get pageLoadFailed;

  /// No description provided for @unbindIosForget.
  ///
  /// In zh, this message translates to:
  /// **'iPhone 自己的配对记录 App 删不掉：之后到 设置 › 蓝牙 › {name} › 忽略此设备；以后要在这台 iPhone 上再绑定它，必须先忽略。'**
  String unbindIosForget(Object name);

  /// No description provided for @cancel.
  ///
  /// In zh, this message translates to:
  /// **'取消'**
  String get cancel;

  /// No description provided for @remove.
  ///
  /// In zh, this message translates to:
  /// **'移除'**
  String get remove;

  /// No description provided for @removeRecorder.
  ///
  /// In zh, this message translates to:
  /// **'移除这台设备'**
  String get removeRecorder;

  /// No description provided for @removeRecorderSub.
  ///
  /// In zh, this message translates to:
  /// **'这台手机不再连接它，不影响其他设备和手机麦克风'**
  String get removeRecorderSub;

  /// No description provided for @removeRecorderTitle.
  ///
  /// In zh, this message translates to:
  /// **'移除 {name}？'**
  String removeRecorderTitle(Object name);

  /// No description provided for @removeRecorderBody.
  ///
  /// In zh, this message translates to:
  /// **'这台手机将不再连接它，不影响其他设备和手机麦克风。设备里的录音不会删除，同账号的其他手机不受影响。\n\n如需重新配对或交给他人，长按录音豆按键 10 秒（进入绿灯呼吸配对模式）。'**
  String get removeRecorderBody;

  /// No description provided for @removeBeanBody.
  ///
  /// In zh, this message translates to:
  /// **'这台手机将不再连接这颗录音豆，不影响其他设备和手机麦克风。录音豆本身和里面未取回的录音都不会更改。'**
  String get removeBeanBody;

  /// No description provided for @resetPairing.
  ///
  /// In zh, this message translates to:
  /// **'重置设备蓝牙配对'**
  String get resetPairing;

  /// No description provided for @resetPairingSub.
  ///
  /// In zh, this message translates to:
  /// **'仅在无法长按设备按键时使用：清除设备上的手机配对，保留设备里的录音'**
  String get resetPairingSub;

  /// No description provided for @resetPairingOffline.
  ///
  /// In zh, this message translates to:
  /// **'连上录音设备后可用'**
  String get resetPairingOffline;

  /// No description provided for @connectedCatchingUp.
  ///
  /// In zh, this message translates to:
  /// **'已连接 · 补传中'**
  String get connectedCatchingUp;

  /// No description provided for @syncing.
  ///
  /// In zh, this message translates to:
  /// **'同步中'**
  String get syncing;

  /// No description provided for @connecting.
  ///
  /// In zh, this message translates to:
  /// **'连接中'**
  String get connecting;

  /// No description provided for @cardFreeOf.
  ///
  /// In zh, this message translates to:
  /// **'可用，共 {total}'**
  String cardFreeOf(Object total);

  /// No description provided for @addRecorder.
  ///
  /// In zh, this message translates to:
  /// **'添加录音设备'**
  String get addRecorder;

  /// No description provided for @addAgain.
  ///
  /// In zh, this message translates to:
  /// **'重新添加'**
  String get addAgain;

  /// No description provided for @notBound.
  ///
  /// In zh, this message translates to:
  /// **'未绑定'**
  String get notBound;

  /// No description provided for @recorderUnboundHelp.
  ///
  /// In zh, this message translates to:
  /// **'录音设备绑定到这台手机后开始录音：手机在附近时实时上传，不在时存进它的卡里，回来后在后台自动补传，实时上传照常。没绑定时它不录音，现在用的是手机麦克风。'**
  String get recorderUnboundHelp;

  /// No description provided for @kickedChip.
  ///
  /// In zh, this message translates to:
  /// **'配对已失效'**
  String get kickedChip;

  /// No description provided for @kickedHelp.
  ///
  /// In zh, this message translates to:
  /// **'配对已失效，这台手机已停止自动重连。请确认设备在手边后重新添加。'**
  String get kickedHelp;

  /// No description provided for @kickedIosForget.
  ///
  /// In zh, this message translates to:
  /// **'重新添加前，先到 iPhone 设置 › 蓝牙 › {name} › 忽略此设备。'**
  String kickedIosForget(Object name);

  /// No description provided for @recorderHelp.
  ///
  /// In zh, this message translates to:
  /// **'录音设备开着就一直在录：手机在附近时实时上传，不在时存进它的卡里，回来后在后台自动补传，实时上传照常。需要时可以暂停。'**
  String get recorderHelp;

  /// No description provided for @pauseRecording.
  ///
  /// In zh, this message translates to:
  /// **'暂停录音'**
  String get pauseRecording;

  /// No description provided for @pauseNeedsLink.
  ///
  /// In zh, this message translates to:
  /// **'连上录音设备后可以暂停'**
  String get pauseNeedsLink;

  /// No description provided for @pausedResumesIn.
  ///
  /// In zh, this message translates to:
  /// **'已暂停，还剩 {minutes} 分钟，到时自动继续'**
  String pausedResumesIn(Object minutes);

  /// No description provided for @recordingNow.
  ///
  /// In zh, this message translates to:
  /// **'正在录音'**
  String get recordingNow;

  /// No description provided for @liveListening.
  ///
  /// In zh, this message translates to:
  /// **'实时监听'**
  String get liveListening;

  /// No description provided for @listenOnPhone.
  ///
  /// In zh, this message translates to:
  /// **'在这台手机上听'**
  String get listenOnPhone;

  /// No description provided for @listenNeedsLink.
  ///
  /// In zh, this message translates to:
  /// **'连上录音设备后可以听'**
  String get listenNeedsLink;

  /// No description provided for @listenHelp.
  ///
  /// In zh, this message translates to:
  /// **'建议戴耳机；收起或离开本页自动关闭'**
  String get listenHelp;

  /// No description provided for @battery.
  ///
  /// In zh, this message translates to:
  /// **'电量'**
  String get battery;

  /// No description provided for @card.
  ///
  /// In zh, this message translates to:
  /// **'存储卡'**
  String get card;

  /// No description provided for @offlineSync.
  ///
  /// In zh, this message translates to:
  /// **'离线录音同步'**
  String get offlineSync;

  /// No description provided for @fetchingCard.
  ///
  /// In zh, this message translates to:
  /// **'正在取回卡上的录音'**
  String get fetchingCard;

  /// No description provided for @syncLiveHelp.
  ///
  /// In zh, this message translates to:
  /// **'后台补传，实时上传照常'**
  String get syncLiveHelp;

  /// No description provided for @syncFirstHelp.
  ///
  /// In zh, this message translates to:
  /// **'取完正在录的这段（还差 {left}）就开始实时上传'**
  String syncFirstHelp(Object left);

  /// No description provided for @syncIdleHelp.
  ///
  /// In zh, this message translates to:
  /// **'连上后自动取回离线录音'**
  String get syncIdleHelp;

  /// No description provided for @deviceManagement.
  ///
  /// In zh, this message translates to:
  /// **'设备管理'**
  String get deviceManagement;

  /// No description provided for @listenWaiting.
  ///
  /// In zh, this message translates to:
  /// **'等录音设备的声音和对时……'**
  String get listenWaiting;

  /// No description provided for @listenTime.
  ///
  /// In zh, this message translates to:
  /// **'时间'**
  String get listenTime;

  /// No description provided for @listenLevel.
  ///
  /// In zh, this message translates to:
  /// **'电平'**
  String get listenLevel;

  /// No description provided for @listenHum.
  ///
  /// In zh, this message translates to:
  /// **'哼声'**
  String get listenHum;

  /// No description provided for @listenZeros.
  ///
  /// In zh, this message translates to:
  /// **'全0'**
  String get listenZeros;

  /// No description provided for @listenClipped.
  ///
  /// In zh, this message translates to:
  /// **'满幅'**
  String get listenClipped;

  /// No description provided for @listenLost.
  ///
  /// In zh, this message translates to:
  /// **'丢失'**
  String get listenLost;

  /// No description provided for @listenDelay.
  ///
  /// In zh, this message translates to:
  /// **'延迟'**
  String get listenDelay;

  /// No description provided for @listenLegend.
  ///
  /// In zh, this message translates to:
  /// **'延迟里有 {queued} ms 是手机上的缓冲'**
  String listenLegend(Object queued);

  /// No description provided for @firmwareUpdate.
  ///
  /// In zh, this message translates to:
  /// **'固件更新'**
  String get firmwareUpdate;

  /// No description provided for @downloadingFirmware.
  ///
  /// In zh, this message translates to:
  /// **'正在下载固件'**
  String get downloadingFirmware;

  /// No description provided for @downloadFailed.
  ///
  /// In zh, this message translates to:
  /// **'下载失败：{error}'**
  String downloadFailed(Object error);

  /// No description provided for @updateFirmware.
  ///
  /// In zh, this message translates to:
  /// **'升级固件'**
  String get updateFirmware;

  /// No description provided for @unknown.
  ///
  /// In zh, this message translates to:
  /// **'未知'**
  String get unknown;

  /// No description provided for @modelMatches.
  ///
  /// In zh, this message translates to:
  /// **'型号一致：{model}'**
  String modelMatches(Object model);

  /// No description provided for @modelMismatch.
  ///
  /// In zh, this message translates to:
  /// **'型号不符：录音设备是 {model}，固件是 {firmwareModel}，不能升级'**
  String modelMismatch(Object model, Object firmwareModel);

  /// No description provided for @unplugUsbFirst.
  ///
  /// In zh, this message translates to:
  /// **'先拔掉录音设备的 USB：插着 USB 升级会卡在擦除'**
  String get unplugUsbFirst;

  /// No description provided for @keepBattery.
  ///
  /// In zh, this message translates to:
  /// **'电量保持在 30% 以上'**
  String get keepBattery;

  /// No description provided for @keepBatteryNow.
  ///
  /// In zh, this message translates to:
  /// **'电量保持在 30% 以上（现在 {battery}%）'**
  String keepBatteryNow(Object battery);

  /// No description provided for @updateTakesMinutes.
  ///
  /// In zh, this message translates to:
  /// **'升级要几分钟：手机放在录音设备旁边，别关 App；期间不录音也不同步'**
  String get updateTakesMinutes;

  /// No description provided for @updateFailedHelp.
  ///
  /// In zh, this message translates to:
  /// **'中途失败、录音设备不见了：再点升级也连不上，请连接电脑按官网教程通过 USB 恢复'**
  String get updateFailedHelp;

  /// No description provided for @startUpdate.
  ///
  /// In zh, this message translates to:
  /// **'开始升级'**
  String get startUpdate;

  /// No description provided for @forceLowBatteryAction.
  ///
  /// In zh, this message translates to:
  /// **'忽略低电继续'**
  String get forceLowBatteryAction;

  /// No description provided for @forceLowBatteryTitle.
  ///
  /// In zh, this message translates to:
  /// **'忽略低电限制继续升级？'**
  String get forceLowBatteryTitle;

  /// No description provided for @forceLowBatteryBody.
  ///
  /// In zh, this message translates to:
  /// **'当前电量或电压低于建议值（{min}% / {minVolts} V）。若实际电量不足，升级中途断电会中断更新；仅在确认电量读数异常或设备实际有电时强制继续。'**
  String forceLowBatteryBody(Object min, Object minVolts);

  /// No description provided for @forceLowBatteryConfirm.
  ///
  /// In zh, this message translates to:
  /// **'仍要升级'**
  String get forceLowBatteryConfirm;

  /// No description provided for @dfuUsbIdleWarn.
  ///
  /// In zh, this message translates to:
  /// **'已插电 · 充电异常：虽已插电但电池电量极低或未检出，升级期间切勿碰触充电线以免断电'**
  String get dfuUsbIdleWarn;

  /// No description provided for @dfuUsbIdleWarnNow.
  ///
  /// In zh, this message translates to:
  /// **'已插电 · 充电异常（当前 {reading}）：虽已插电但电池电量极低或未检出，升级期间切勿碰触充电线以免断电'**
  String dfuUsbIdleWarnNow(Object reading);

  /// No description provided for @seconds.
  ///
  /// In zh, this message translates to:
  /// **'{seconds} 秒'**
  String seconds(Object seconds);

  /// No description provided for @minutesSeconds.
  ///
  /// In zh, this message translates to:
  /// **'{minutes} 分 {seconds} 秒'**
  String minutesSeconds(Object minutes, Object seconds);

  /// No description provided for @checking.
  ///
  /// In zh, this message translates to:
  /// **'检查中'**
  String get checking;

  /// No description provided for @updateAvailable.
  ///
  /// In zh, this message translates to:
  /// **'有新版本'**
  String get updateAvailable;

  /// No description provided for @upToDate.
  ///
  /// In zh, this message translates to:
  /// **'已是最新'**
  String get upToDate;

  /// No description provided for @noFirmware.
  ///
  /// In zh, this message translates to:
  /// **'没有固件'**
  String get noFirmware;

  /// No description provided for @version.
  ///
  /// In zh, this message translates to:
  /// **'版本'**
  String get version;

  /// No description provided for @currentVersion.
  ///
  /// In zh, this message translates to:
  /// **'当前版本'**
  String get currentVersion;

  /// No description provided for @versionNotKnownYet.
  ///
  /// In zh, this message translates to:
  /// **'还不知道：连上录音设备后读取'**
  String get versionNotKnownYet;

  /// No description provided for @latestVersion.
  ///
  /// In zh, this message translates to:
  /// **'最新版本'**
  String get latestVersion;

  /// No description provided for @releasedAt.
  ///
  /// In zh, this message translates to:
  /// **'发布于 {when}'**
  String releasedAt(Object when);

  /// No description provided for @lookupFailed.
  ///
  /// In zh, this message translates to:
  /// **'查不到：{error}'**
  String lookupFailed(Object error);

  /// No description provided for @askingServer.
  ///
  /// In zh, this message translates to:
  /// **'正在查服务器'**
  String get askingServer;

  /// No description provided for @noFirmwareFor.
  ///
  /// In zh, this message translates to:
  /// **'服务器上还没有 {model} 的固件'**
  String noFirmwareFor(Object model);

  /// No description provided for @lrP1UsbOnly.
  ///
  /// In zh, this message translates to:
  /// **'LR-P1 只能通过 USB 升级，请连接电脑按官网教程操作（蓝牙升级中途断开，也用这个办法恢复）'**
  String get lrP1UsbOnly;

  /// No description provided for @updateToLatest.
  ///
  /// In zh, this message translates to:
  /// **'升级到最新版本'**
  String get updateToLatest;

  /// No description provided for @alreadyLatest.
  ///
  /// In zh, this message translates to:
  /// **'已是最新版本'**
  String get alreadyLatest;

  /// No description provided for @changelog.
  ///
  /// In zh, this message translates to:
  /// **'更新日志'**
  String get changelog;

  /// No description provided for @noReleases.
  ///
  /// In zh, this message translates to:
  /// **'还没有发布过的版本'**
  String get noReleases;

  /// No description provided for @tagLatest.
  ///
  /// In zh, this message translates to:
  /// **'最新'**
  String get tagLatest;

  /// No description provided for @tagCurrent.
  ///
  /// In zh, this message translates to:
  /// **'当前'**
  String get tagCurrent;

  /// No description provided for @noNotes.
  ///
  /// In zh, this message translates to:
  /// **'没有说明'**
  String get noNotes;

  /// No description provided for @recentUpdates.
  ///
  /// In zh, this message translates to:
  /// **'最近的升级'**
  String get recentUpdates;

  /// No description provided for @noUpdates90Days.
  ///
  /// In zh, this message translates to:
  /// **'最近 90 天没有升级过'**
  String get noUpdates90Days;

  /// No description provided for @succeeded.
  ///
  /// In zh, this message translates to:
  /// **'成功'**
  String get succeeded;

  /// No description provided for @failed.
  ///
  /// In zh, this message translates to:
  /// **'失败'**
  String get failed;

  /// No description provided for @noResult.
  ///
  /// In zh, this message translates to:
  /// **'没有结果'**
  String get noResult;

  /// No description provided for @took.
  ///
  /// In zh, this message translates to:
  /// **'用时 {duration}'**
  String took(Object duration);

  /// No description provided for @serverNoTask.
  ///
  /// In zh, this message translates to:
  /// **'服务端还没有 {device} 的处理任务'**
  String serverNoTask(Object device);

  /// No description provided for @serverStatusFailed.
  ///
  /// In zh, this message translates to:
  /// **'取不到服务端状态：{error}'**
  String serverStatusFailed(Object error);

  /// No description provided for @hoursMinutes.
  ///
  /// In zh, this message translates to:
  /// **'{hours} 小时 {minutes} 分'**
  String hoursMinutes(Object hours, Object minutes);

  /// No description provided for @minutes.
  ///
  /// In zh, this message translates to:
  /// **'{minutes} 分钟'**
  String minutes(Object minutes);

  /// No description provided for @recordingUploading.
  ///
  /// In zh, this message translates to:
  /// **'录音中，边录边传'**
  String get recordingUploading;

  /// No description provided for @recordingUploadsPaused.
  ///
  /// In zh, this message translates to:
  /// **'录音中，上传已暂停'**
  String get recordingUploadsPaused;

  /// No description provided for @uploadsPausedChip.
  ///
  /// In zh, this message translates to:
  /// **'上传已暂停'**
  String get uploadsPausedChip;

  /// No description provided for @uploading.
  ///
  /// In zh, this message translates to:
  /// **'正在上传'**
  String get uploading;

  /// No description provided for @waitingToUpload.
  ///
  /// In zh, this message translates to:
  /// **'等待上传'**
  String get waitingToUpload;

  /// No description provided for @allUploaded.
  ///
  /// In zh, this message translates to:
  /// **'已全部上传'**
  String get allUploaded;

  /// No description provided for @toUpload.
  ///
  /// In zh, this message translates to:
  /// **'待传'**
  String get toUpload;

  /// No description provided for @pieces.
  ///
  /// In zh, this message translates to:
  /// **'{count} 块'**
  String pieces(Object count);

  /// No description provided for @noBacklog.
  ///
  /// In zh, this message translates to:
  /// **'没有积压'**
  String get noBacklog;

  /// No description provided for @pendingSub.
  ///
  /// In zh, this message translates to:
  /// **'{size} · 最早录于 {when}'**
  String pendingSub(Object size, Object when);

  /// No description provided for @sentThisRun.
  ///
  /// In zh, this message translates to:
  /// **'本次已传'**
  String get sentThisRun;

  /// No description provided for @sinceStart.
  ///
  /// In zh, this message translates to:
  /// **'这次开机以来'**
  String get sinceStart;

  /// No description provided for @uploadNow.
  ///
  /// In zh, this message translates to:
  /// **'立即上传'**
  String get uploadNow;

  /// No description provided for @serverProcessing.
  ///
  /// In zh, this message translates to:
  /// **'服务端处理'**
  String get serverProcessing;

  /// No description provided for @loading.
  ///
  /// In zh, this message translates to:
  /// **'加载中…'**
  String get loading;

  /// No description provided for @caughtUp.
  ///
  /// In zh, this message translates to:
  /// **'已追上，录音都已转写'**
  String get caughtUp;

  /// No description provided for @serverBehind.
  ///
  /// In zh, this message translates to:
  /// **'还有 {span} 录音待处理 · 排队 {queued} 块'**
  String serverBehind(Object span, Object queued);

  /// No description provided for @finalsHeld.
  ///
  /// In zh, this message translates to:
  /// **'定稿停在 {when}，等手机在后台补传卡里更早的录音{backlog}，补完再接着定稿；初稿和实时分析照常'**
  String finalsHeld(Object when, Object backlog);

  /// No description provided for @backlogLeft.
  ///
  /// In zh, this message translates to:
  /// **'（还有 {size}）'**
  String backlogLeft(Object size);

  /// No description provided for @backlogLeftEta.
  ///
  /// In zh, this message translates to:
  /// **'（还有 {size}，约 {eta}）'**
  String backlogLeftEta(Object size, Object eta);

  /// No description provided for @etaDone.
  ///
  /// In zh, this message translates to:
  /// **'预计约 {span} 后完成'**
  String etaDone(Object span);

  /// No description provided for @received.
  ///
  /// In zh, this message translates to:
  /// **'已收到'**
  String get received;

  /// No description provided for @finalized.
  ///
  /// In zh, this message translates to:
  /// **'已定稿'**
  String get finalized;

  /// No description provided for @bindTitle.
  ///
  /// In zh, this message translates to:
  /// **'绑定 {name}？'**
  String bindTitle(Object name);

  /// No description provided for @pairConfirmV2.
  ///
  /// In zh, this message translates to:
  /// **'请核对设备名。这台录音设备将绑定到当前账号，其他账号无法连接。若以后换绑到新账号，会先请你确认，再清除设备内的旧录音。'**
  String get pairConfirmV2;

  /// No description provided for @pairConfirm.
  ///
  /// In zh, this message translates to:
  /// **'请核对设备名。将通过普通蓝牙配对并连接使用，无需额外账号验证。'**
  String get pairConfirm;

  /// No description provided for @beanConfirm.
  ///
  /// In zh, this message translates to:
  /// **'请核对录音豆名称。本机将直接通过蓝牙连接录音，不会更改原厂绑定。'**
  String get beanConfirm;

  /// No description provided for @sameName.
  ///
  /// In zh, this message translates to:
  /// **'发现同名设备，请分开后重扫'**
  String get sameName;

  /// No description provided for @ownershipDenied.
  ///
  /// In zh, this message translates to:
  /// **'无法连接这台录音设备。请确认它已绑定当前账号，或长按录音豆按键 10 秒后重试。'**
  String get ownershipDenied;

  /// No description provided for @accountUnverified.
  ///
  /// In zh, this message translates to:
  /// **'暂时无法验证账号，请联网重试。仍无法连接时，请重新登录。'**
  String get accountUnverified;

  /// No description provided for @recorderUnreachable.
  ///
  /// In zh, this message translates to:
  /// **'没有连上这台录音设备。请确认它已开机并在手机附近，然后重试。'**
  String get recorderUnreachable;

  /// No description provided for @clearPending.
  ///
  /// In zh, this message translates to:
  /// **'设备尚未确认清除配对，请靠近设备后重试'**
  String get clearPending;

  /// No description provided for @clearConfirmed.
  ///
  /// In zh, this message translates to:
  /// **'已清除设备上的配对'**
  String get clearConfirmed;

  /// No description provided for @managedClear.
  ///
  /// In zh, this message translates to:
  /// **'已清除设备上的配对'**
  String get managedClear;

  /// No description provided for @allow.
  ///
  /// In zh, this message translates to:
  /// **'允许'**
  String get allow;

  /// No description provided for @bluetoothOff.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙没有打开：打开后这里会开始找录音设备'**
  String get bluetoothOff;

  /// No description provided for @permissions.
  ///
  /// In zh, this message translates to:
  /// **'权限'**
  String get permissions;

  /// No description provided for @permBluetooth.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙'**
  String get permBluetooth;

  /// No description provided for @permNearbyDevices.
  ///
  /// In zh, this message translates to:
  /// **'附近的设备'**
  String get permNearbyDevices;

  /// No description provided for @permBluetoothWhy.
  ///
  /// In zh, this message translates to:
  /// **'找到并连接录音设备'**
  String get permBluetoothWhy;

  /// No description provided for @permNotifications.
  ///
  /// In zh, this message translates to:
  /// **'通知'**
  String get permNotifications;

  /// No description provided for @permNotificationsWhy.
  ///
  /// In zh, this message translates to:
  /// **'后台连接录音设备时要显示一条通知'**
  String get permNotificationsWhy;

  /// No description provided for @permBackground.
  ///
  /// In zh, this message translates to:
  /// **'后台运行'**
  String get permBackground;

  /// No description provided for @permBackgroundWhy.
  ///
  /// In zh, this message translates to:
  /// **'不受电池优化限制，录音设备才能整天连着'**
  String get permBackgroundWhy;

  /// No description provided for @permXiaomi.
  ///
  /// In zh, this message translates to:
  /// **'小米：锁定 App'**
  String get permXiaomi;

  /// No description provided for @xiaomiLockHow.
  ///
  /// In zh, this message translates to:
  /// **'在最近任务里长按 AllDayRec → 锁定，一键清理和上滑清理就不会关掉它。再打开自启动，省电策略设为「无限制」。'**
  String get xiaomiLockHow;

  /// No description provided for @xiaomiAutostart.
  ///
  /// In zh, this message translates to:
  /// **'自启动'**
  String get xiaomiAutostart;

  /// No description provided for @xiaomiPowerSaver.
  ///
  /// In zh, this message translates to:
  /// **'省电策略'**
  String get xiaomiPowerSaver;

  /// No description provided for @xiaomiDone.
  ///
  /// In zh, this message translates to:
  /// **'我已设置'**
  String get xiaomiDone;

  /// No description provided for @cleanedTitle.
  ///
  /// In zh, this message translates to:
  /// **'刚才被系统清理关掉了'**
  String get cleanedTitle;

  /// No description provided for @cleanedBody.
  ///
  /// In zh, this message translates to:
  /// **'{time} 小米的清理把 AllDayRec 停了，断开的这段没录上。'**
  String cleanedBody(Object time);

  /// No description provided for @gotIt.
  ///
  /// In zh, this message translates to:
  /// **'知道了'**
  String get gotIt;

  /// No description provided for @addRecorderHelp.
  ///
  /// In zh, this message translates to:
  /// **'打开录音设备（插上充电线即可）。没绑定的录音设备蓝灯慢闪，名字印在它身上，或看标着「最近」的那台。'**
  String get addRecorderHelp;

  /// No description provided for @searchingNearby.
  ///
  /// In zh, this message translates to:
  /// **'正在找附近的录音设备…'**
  String get searchingNearby;

  /// No description provided for @signalNear.
  ///
  /// In zh, this message translates to:
  /// **'就在旁边'**
  String get signalNear;

  /// No description provided for @signalMid.
  ///
  /// In zh, this message translates to:
  /// **'附近'**
  String get signalMid;

  /// No description provided for @signalFar.
  ///
  /// In zh, this message translates to:
  /// **'较远'**
  String get signalFar;

  /// No description provided for @signalLost.
  ///
  /// In zh, this message translates to:
  /// **'信号弱，暂时找不到'**
  String get signalLost;

  /// No description provided for @busyOtherPhone.
  ///
  /// In zh, this message translates to:
  /// **'请先在原手机暂停重连'**
  String get busyOtherPhone;

  /// No description provided for @boundOtherPhone.
  ///
  /// In zh, this message translates to:
  /// **'已有配对'**
  String get boundOtherPhone;

  /// No description provided for @oldFirmware.
  ///
  /// In zh, this message translates to:
  /// **'旧固件，状态未知'**
  String get oldFirmware;

  /// No description provided for @bind.
  ///
  /// In zh, this message translates to:
  /// **'绑定'**
  String get bind;

  /// No description provided for @nearest.
  ///
  /// In zh, this message translates to:
  /// **'最近'**
  String get nearest;

  /// No description provided for @server.
  ///
  /// In zh, this message translates to:
  /// **'服务器'**
  String get server;

  /// No description provided for @serverAddress.
  ///
  /// In zh, this message translates to:
  /// **'服务器地址'**
  String get serverAddress;

  /// No description provided for @startServer.
  ///
  /// In zh, this message translates to:
  /// **'我还没有服务器'**
  String get startServer;

  /// No description provided for @nearbyServers.
  ///
  /// In zh, this message translates to:
  /// **'附近的服务器'**
  String get nearbyServers;

  /// No description provided for @searchingServers.
  ///
  /// In zh, this message translates to:
  /// **'正在查找附近的服务器…'**
  String get searchingServers;

  /// No description provided for @noServersFound.
  ///
  /// In zh, this message translates to:
  /// **'未发现服务器。请检查本地网络权限，或扫码、手动连接。'**
  String get noServersFound;

  /// No description provided for @manualConnect.
  ///
  /// In zh, this message translates to:
  /// **'手动连接'**
  String get manualConnect;

  /// No description provided for @pairCheck.
  ///
  /// In zh, this message translates to:
  /// **'核对数字'**
  String get pairCheck;

  /// No description provided for @pairPrompt.
  ///
  /// In zh, this message translates to:
  /// **'请在电脑或网页上核对数字。相同才点「允许」，不同请拒绝。请求两分钟内有效。'**
  String get pairPrompt;

  /// No description provided for @pairRejected.
  ///
  /// In zh, this message translates to:
  /// **'电脑已拒绝连接。'**
  String get pairRejected;

  /// No description provided for @pairExpired.
  ///
  /// In zh, this message translates to:
  /// **'请求已过期或已使用，请重新连接。'**
  String get pairExpired;

  /// No description provided for @pairForbidden.
  ///
  /// In zh, this message translates to:
  /// **'配对未开启或网络受限。请用局域网或 Tailscale 直连，避开公网和代理。'**
  String get pairForbidden;

  /// No description provided for @pairLimited.
  ///
  /// In zh, this message translates to:
  /// **'请求过于频繁，请稍后重试。'**
  String get pairLimited;

  /// No description provided for @pairInvalid.
  ///
  /// In zh, this message translates to:
  /// **'核对失败，请重新连接。'**
  String get pairInvalid;

  /// No description provided for @pairUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'无法配对，请检查网络或改用扫码连接。'**
  String get pairUnavailable;

  /// No description provided for @serverFound.
  ///
  /// In zh, this message translates to:
  /// **'已验证服务器新地址，继续上传。'**
  String get serverFound;

  /// No description provided for @startOpenFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法打开浏览器。'**
  String get startOpenFailed;

  /// No description provided for @connectServer.
  ///
  /// In zh, this message translates to:
  /// **'连接服务器'**
  String get connectServer;

  /// No description provided for @connectAction.
  ///
  /// In zh, this message translates to:
  /// **'连接'**
  String get connectAction;

  /// No description provided for @connectionRequired.
  ///
  /// In zh, this message translates to:
  /// **'请先连接服务器'**
  String get connectionRequired;

  /// No description provided for @uploadsPaused.
  ///
  /// In zh, this message translates to:
  /// **'上传已暂停，连接后可继续。'**
  String get uploadsPaused;

  /// No description provided for @noMicInput.
  ///
  /// In zh, this message translates to:
  /// **'未检测到麦克风声音，请检查静音设置或音频输入。'**
  String get noMicInput;

  /// No description provided for @invalidServer.
  ///
  /// In zh, this message translates to:
  /// **'请输入完整的 HTTP 或 HTTPS 地址。'**
  String get invalidServer;

  /// No description provided for @tokenRequired.
  ///
  /// In zh, this message translates to:
  /// **'请输入访问令牌。'**
  String get tokenRequired;

  /// No description provided for @hideToken.
  ///
  /// In zh, this message translates to:
  /// **'隐藏令牌'**
  String get hideToken;

  /// No description provided for @showToken.
  ///
  /// In zh, this message translates to:
  /// **'显示令牌'**
  String get showToken;

  /// No description provided for @serverHint.
  ///
  /// In zh, this message translates to:
  /// **'https://example.com'**
  String get serverHint;

  /// No description provided for @commandOffline.
  ///
  /// In zh, this message translates to:
  /// **'录音设备未连接，请确认设备已开机并在手机附近。'**
  String get commandOffline;

  /// No description provided for @scanCode.
  ///
  /// In zh, this message translates to:
  /// **'扫描二维码'**
  String get scanCode;

  /// No description provided for @recorderCommand.
  ///
  /// In zh, this message translates to:
  /// **'允许服务器向这台录音设备发送设置命令吗？'**
  String get recorderCommand;

  /// No description provided for @allowCommand.
  ///
  /// In zh, this message translates to:
  /// **'允许'**
  String get allowCommand;

  /// No description provided for @scanToSignIn.
  ///
  /// In zh, this message translates to:
  /// **'扫码连接'**
  String get scanToSignIn;

  /// No description provided for @connectIntro.
  ///
  /// In zh, this message translates to:
  /// **'AllDayRec 把日常对话录下来，整理成文字、摘要和待办。录音存在你自己的服务器上。'**
  String get connectIntro;

  /// No description provided for @scanHint.
  ///
  /// In zh, this message translates to:
  /// **'在服务器网页打开「连接手机」，即可显示二维码。'**
  String get scanHint;

  /// No description provided for @noServerYet.
  ///
  /// In zh, this message translates to:
  /// **'还没有服务器？'**
  String get noServerYet;

  /// No description provided for @viewDemo.
  ///
  /// In zh, this message translates to:
  /// **'先看演示'**
  String get viewDemo;

  /// No description provided for @setupGuide.
  ///
  /// In zh, this message translates to:
  /// **'搭建教程'**
  String get setupGuide;

  /// No description provided for @demoUrl.
  ///
  /// In zh, this message translates to:
  /// **'https://alldayrec.suyiiyii.top/demo/'**
  String get demoUrl;

  /// No description provided for @setupGuideUrl.
  ///
  /// In zh, this message translates to:
  /// **'https://alldayrec.suyiiyii.top/tutorial/first-run.html'**
  String get setupGuideUrl;

  /// No description provided for @deviceName.
  ///
  /// In zh, this message translates to:
  /// **'设备名'**
  String get deviceName;

  /// No description provided for @deviceNameHelp.
  ///
  /// In zh, this message translates to:
  /// **'取自系统设置里的手机名称；连接录音设备时，将使用录音设备名称'**
  String get deviceNameHelp;

  /// No description provided for @recordingSection.
  ///
  /// In zh, this message translates to:
  /// **'录音'**
  String get recordingSection;

  /// No description provided for @lockScreenTalk.
  ///
  /// In zh, this message translates to:
  /// **'通知与锁屏显示'**
  String get lockScreenTalk;

  /// No description provided for @lockScreenTalkHelp.
  ///
  /// In zh, this message translates to:
  /// **'正在进行的对话和实时 AI 总结默认静默显示在通知和锁屏上。如需在锁屏隐藏内容，请在系统通知隐私设置中开启隐藏敏感内容'**
  String get lockScreenTalkHelp;

  /// No description provided for @copiesOff.
  ///
  /// In zh, this message translates to:
  /// **'不保留'**
  String get copiesOff;

  /// No description provided for @copiesThree.
  ///
  /// In zh, this message translates to:
  /// **'3 天'**
  String get copiesThree;

  /// No description provided for @copiesThirty.
  ///
  /// In zh, this message translates to:
  /// **'30 天'**
  String get copiesThirty;

  /// No description provided for @copiesForever.
  ///
  /// In zh, this message translates to:
  /// **'一直保留'**
  String get copiesForever;

  /// No description provided for @copiesExternal.
  ///
  /// In zh, this message translates to:
  /// **'已选文件夹 · 长期保留'**
  String get copiesExternal;

  /// No description provided for @copiesAfterAck.
  ///
  /// In zh, this message translates to:
  /// **'只管这台手机上已上传录音的额外副本，不影响你的服务器上已保存的录音。保留时间从服务器确认收到时起算。待上传的录音不会清理。'**
  String get copiesAfterAck;

  /// No description provided for @copiesUpgrade.
  ///
  /// In zh, this message translates to:
  /// **'只管这台手机上已上传录音的额外副本，不影响你的服务器上已保存的录音。以前的副本一直保留，请选择保留时间。选 3 天或 30 天后，旧副本也会从今天起倒计时清理。待上传的录音不受影响。'**
  String get copiesUpgrade;

  /// No description provided for @copiesPick.
  ///
  /// In zh, this message translates to:
  /// **'选择长期保存文件夹'**
  String get copiesPick;

  /// No description provided for @copiesFiles.
  ///
  /// In zh, this message translates to:
  /// **'可选 iCloud 云盘。只在所选位置保留，不自动清理。'**
  String get copiesFiles;

  /// No description provided for @copiesProvider.
  ///
  /// In zh, this message translates to:
  /// **'只在所选位置保留，不自动清理。'**
  String get copiesProvider;

  /// No description provided for @copiesFailed.
  ///
  /// In zh, this message translates to:
  /// **'部分已上传录音暂存在 App 内，请到设置中重试。'**
  String get copiesFailed;

  /// No description provided for @copiesTemporary.
  ///
  /// In zh, this message translates to:
  /// **'暂存的录音副本'**
  String get copiesTemporary;

  /// No description provided for @copiesConfirmRemoval.
  ///
  /// In zh, this message translates to:
  /// **'仅移除这台手机上的暂存副本。服务器已收到这些录音，不受影响。待上传的录音会保留在手机上。'**
  String get copiesConfirmRemoval;

  /// No description provided for @copiesRetryLocal.
  ///
  /// In zh, this message translates to:
  /// **'请释放空间后重试，将暂存副本保存到这台手机。'**
  String get copiesRetryLocal;

  /// No description provided for @copiesRetryFolder.
  ///
  /// In zh, this message translates to:
  /// **'请检查文件夹权限或重新选择文件夹，再重试保存。'**
  String get copiesRetryFolder;

  /// No description provided for @copiesRetryOff.
  ///
  /// In zh, this message translates to:
  /// **'已关闭保留。点重试可移除这台手机上的暂存副本，只处理服务器已确认收到的录音。'**
  String get copiesRetryOff;

  /// No description provided for @copiesRemoveTitle.
  ///
  /// In zh, this message translates to:
  /// **'移除暂存副本？'**
  String get copiesRemoveTitle;

  /// No description provided for @copiesRemove.
  ///
  /// In zh, this message translates to:
  /// **'移除副本'**
  String get copiesRemove;

  /// No description provided for @copiesLow.
  ///
  /// In zh, this message translates to:
  /// **'手机剩余空间不足 1 GB。请尽快腾出空间，以免录音中断。'**
  String get copiesLow;

  /// No description provided for @copiesFull.
  ///
  /// In zh, this message translates to:
  /// **'录音写入失败。请腾出空间后重新开始录音。待上传录音已保留。'**
  String get copiesFull;

  /// No description provided for @dfuUsbRequired.
  ///
  /// In zh, this message translates to:
  /// **'当前设备版本需用电脑连接 USB 更新'**
  String get dfuUsbRequired;

  /// No description provided for @dfuBootUnknown.
  ///
  /// In zh, this message translates to:
  /// **'无法读取设备版本，蓝牙更新可能卡住，建议取消并通过电脑 USB 更新'**
  String get dfuBootUnknown;

  /// No description provided for @localNetworkDenied.
  ///
  /// In zh, this message translates to:
  /// **'请在系统设置中允许附近设备权限，以连接局域网服务器。'**
  String get localNetworkDenied;

  /// No description provided for @keepRecordings.
  ///
  /// In zh, this message translates to:
  /// **'在手机上保留录音副本'**
  String get keepRecordings;

  /// No description provided for @keepRecordingsIos.
  ///
  /// In zh, this message translates to:
  /// **'上传后存到「文件」App › 我的 iPhone › AllDayRec › recordings › 日期'**
  String get keepRecordingsIos;

  /// No description provided for @keepRecordingsAndroid.
  ///
  /// In zh, this message translates to:
  /// **'上传后存到 Android/data/{dir}/files/recordings/日期/'**
  String keepRecordingsAndroid(Object dir);

  /// No description provided for @pieceLength.
  ///
  /// In zh, this message translates to:
  /// **'录音分段时长'**
  String get pieceLength;

  /// No description provided for @piecesIos.
  ///
  /// In zh, this message translates to:
  /// **'前台 {foreground} 秒 · 后台 {background} 秒'**
  String piecesIos(Object foreground, Object background);

  /// No description provided for @piecesAndroid.
  ///
  /// In zh, this message translates to:
  /// **'前台 {foreground} 秒 · 后台 {background} 秒 · 熄屏 {screenOff} 秒'**
  String piecesAndroid(Object foreground, Object background, Object screenOff);

  /// No description provided for @save.
  ///
  /// In zh, this message translates to:
  /// **'保存'**
  String get save;

  /// No description provided for @notSignInQr.
  ///
  /// In zh, this message translates to:
  /// **'不是登录二维码，请在网页的「连接手机」里扫'**
  String get notSignInQr;

  /// No description provided for @pickFromAlbum.
  ///
  /// In zh, this message translates to:
  /// **'从相册选择'**
  String get pickFromAlbum;

  /// No description provided for @qrCameraUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'相机不可用。请在系统设置中检查相机权限，或从相册选图。'**
  String get qrCameraUnavailable;

  /// No description provided for @noQrInPhoto.
  ///
  /// In zh, this message translates to:
  /// **'图片里没找到二维码'**
  String get noQrInPhoto;

  /// No description provided for @onBattery.
  ///
  /// In zh, this message translates to:
  /// **'用电池'**
  String get onBattery;

  /// No description provided for @charging.
  ///
  /// In zh, this message translates to:
  /// **'充电中'**
  String get charging;

  /// No description provided for @charged.
  ///
  /// In zh, this message translates to:
  /// **'已充满'**
  String get charged;

  /// No description provided for @chargeAnomaly.
  ///
  /// In zh, this message translates to:
  /// **'已插电 · 充电异常'**
  String get chargeAnomaly;

  /// No description provided for @caseBattery.
  ///
  /// In zh, this message translates to:
  /// **'充电仓 {percent}%'**
  String caseBattery(Object percent);

  /// No description provided for @cardFullTile.
  ///
  /// In zh, this message translates to:
  /// **'已满'**
  String get cardFullTile;

  /// No description provided for @cardFullSub.
  ///
  /// In zh, this message translates to:
  /// **'离线录音已停止'**
  String get cardFullSub;

  /// No description provided for @cardBusyTile.
  ///
  /// In zh, this message translates to:
  /// **'暂不可用'**
  String get cardBusyTile;

  /// No description provided for @cardBusySub.
  ///
  /// In zh, this message translates to:
  /// **'在电脑上推出，再拔掉 USB 线'**
  String get cardBusySub;

  /// No description provided for @cardNoneTile.
  ///
  /// In zh, this message translates to:
  /// **'没插卡'**
  String get cardNoneTile;

  /// No description provided for @cardNoneSub.
  ///
  /// In zh, this message translates to:
  /// **'手机不在旁边时录不下来'**
  String get cardNoneSub;

  /// No description provided for @cardErrorTile.
  ///
  /// In zh, this message translates to:
  /// **'出错'**
  String get cardErrorTile;

  /// No description provided for @cardErrorSub.
  ///
  /// In zh, this message translates to:
  /// **'重插或换一张卡'**
  String get cardErrorSub;

  /// No description provided for @cardBlankTile.
  ///
  /// In zh, this message translates to:
  /// **'未格式化'**
  String get cardBlankTile;

  /// No description provided for @cardBlankSub.
  ///
  /// In zh, this message translates to:
  /// **'格式化后才能离线录音'**
  String get cardBlankSub;

  /// No description provided for @cardForeignTile.
  ///
  /// In zh, this message translates to:
  /// **'无法识别'**
  String get cardForeignTile;

  /// No description provided for @cardForeignSub.
  ///
  /// In zh, this message translates to:
  /// **'先在电脑上备份，再格式化'**
  String get cardForeignSub;

  /// No description provided for @cardFormattingTile.
  ///
  /// In zh, this message translates to:
  /// **'格式化中'**
  String get cardFormattingTile;

  /// No description provided for @formatCard.
  ///
  /// In zh, this message translates to:
  /// **'格式化存储卡'**
  String get formatCard;

  /// No description provided for @formatCardTitle.
  ///
  /// In zh, this message translates to:
  /// **'格式化存储卡？'**
  String get formatCardTitle;

  /// No description provided for @formatCardBody.
  ///
  /// In zh, this message translates to:
  /// **'卡上原有的内容会全部清空，没法恢复。\n\n容量 {size}，格式化成 {fs}，约需几十秒；期间录音只走实时上传，请让手机待在录音设备旁边。'**
  String formatCardBody(String size, String fs);

  /// No description provided for @formatCardGo.
  ///
  /// In zh, this message translates to:
  /// **'清空并格式化'**
  String get formatCardGo;

  /// No description provided for @formatCardWait.
  ///
  /// In zh, this message translates to:
  /// **'正在格式化，约需几十秒，请让手机待在录音设备旁边'**
  String get formatCardWait;

  /// No description provided for @formatCardDone.
  ///
  /// In zh, this message translates to:
  /// **'格式化完成，容量 {size}。录音设备已开始往卡上录音。'**
  String formatCardDone(String size);

  /// No description provided for @formatFailHasFs.
  ///
  /// In zh, this message translates to:
  /// **'没有格式化：卡上现在有文件系统或分区，卡上的内容都还在。'**
  String get formatFailHasFs;

  /// No description provided for @formatFailChanged.
  ///
  /// In zh, this message translates to:
  /// **'没有格式化：录音设备里的卡换过了。请再看一眼卡的容量，重新点格式化。'**
  String get formatFailChanged;

  /// No description provided for @formatFailNoCard.
  ///
  /// In zh, this message translates to:
  /// **'没有格式化：录音设备读不到卡。请把卡拔出来重新插好再试。'**
  String get formatFailNoCard;

  /// No description provided for @formatFailWrite.
  ///
  /// In zh, this message translates to:
  /// **'格式化没有成功：卡写不进去，可能坏了。请换一张卡。'**
  String get formatFailWrite;

  /// No description provided for @formatFailNoAnswer.
  ///
  /// In zh, this message translates to:
  /// **'录音设备没有回应，可能断开了。等它重新连上后看存储卡状态：显示“未格式化”就再试一次。'**
  String get formatFailNoAnswer;

  /// No description provided for @ok.
  ///
  /// In zh, this message translates to:
  /// **'知道了'**
  String get ok;

  /// No description provided for @advBattery.
  ///
  /// In zh, this message translates to:
  /// **'电池 {volts} V'**
  String advBattery(Object volts);

  /// No description provided for @advCardOk.
  ///
  /// In zh, this message translates to:
  /// **'卡正常'**
  String get advCardOk;

  /// No description provided for @advCardFull.
  ///
  /// In zh, this message translates to:
  /// **'卡满'**
  String get advCardFull;

  /// No description provided for @advCardError.
  ///
  /// In zh, this message translates to:
  /// **'卡出错'**
  String get advCardError;

  /// No description provided for @allowInstalls.
  ///
  /// In zh, this message translates to:
  /// **'在打开的设置里允许安装未知应用，回来再点这里'**
  String get allowInstalls;

  /// No description provided for @cannotOpenInstaller.
  ///
  /// In zh, this message translates to:
  /// **'没法打开安装界面：{error}'**
  String cannotOpenInstaller(Object error);

  /// No description provided for @downloadFailedRetry.
  ///
  /// In zh, this message translates to:
  /// **'下载失败：{error}，点这里重试'**
  String downloadFailedRetry(Object error);

  /// No description provided for @downloadingApp.
  ///
  /// In zh, this message translates to:
  /// **'正在下载新版本 {version} · {done} / {total} MB'**
  String downloadingApp(Object version, Object done, Object total);

  /// No description provided for @waitingForNetwork.
  ///
  /// In zh, this message translates to:
  /// **'等待网络，连上后自动继续'**
  String get waitingForNetwork;

  /// No description provided for @appUpdate.
  ///
  /// In zh, this message translates to:
  /// **'有新版本 {version}{size}，点这里更新'**
  String appUpdate(Object version, Object size);

  /// No description provided for @appUpdateSize.
  ///
  /// In zh, this message translates to:
  /// **'（{mb} MB）'**
  String appUpdateSize(Object mb);

  /// No description provided for @notToday.
  ///
  /// In zh, this message translates to:
  /// **'今天不再提示'**
  String get notToday;

  /// No description provided for @checkUpdate.
  ///
  /// In zh, this message translates to:
  /// **'检查更新'**
  String get checkUpdate;

  /// No description provided for @update.
  ///
  /// In zh, this message translates to:
  /// **'更新'**
  String get update;

  /// No description provided for @updateNewer.
  ///
  /// In zh, this message translates to:
  /// **'有新版本 {version}{size}，当前是 {mine}'**
  String updateNewer(Object version, Object size, Object mine);

  /// No description provided for @appUpToDate.
  ///
  /// In zh, this message translates to:
  /// **'已是最新版本 {version}'**
  String appUpToDate(Object version);

  /// No description provided for @updateUnauthorized.
  ///
  /// In zh, this message translates to:
  /// **'登录已失效，请重新扫码登录后再试'**
  String get updateUnauthorized;

  /// No description provided for @updateNoApk.
  ///
  /// In zh, this message translates to:
  /// **'服务器上还没有安卓安装包'**
  String get updateNoApk;

  /// No description provided for @updateOffline.
  ///
  /// In zh, this message translates to:
  /// **'连不上服务器，检查网络后再试（{error}）'**
  String updateOffline(Object error);

  /// No description provided for @updateCheckFailed.
  ///
  /// In zh, this message translates to:
  /// **'检查失败：{error}'**
  String updateCheckFailed(Object error);

  /// No description provided for @iosUpdateHow.
  ///
  /// In zh, this message translates to:
  /// **'当前版本 {version}。iPhone 版通过 App Store 更新。'**
  String iosUpdateHow(Object version);

  /// No description provided for @fdroidUpdateHow.
  ///
  /// In zh, this message translates to:
  /// **'当前版本 {version}。这一版从 F-Droid 安装，更新也在 F-Droid 里进行。'**
  String fdroidUpdateHow(Object version);

  /// No description provided for @storeUpdateHow.
  ///
  /// In zh, this message translates to:
  /// **'当前版本 {version}。这是应用商店版本，更新由应用商店提供。'**
  String storeUpdateHow(Object version);

  /// No description provided for @resume.
  ///
  /// In zh, this message translates to:
  /// **'继续'**
  String get resume;

  /// No description provided for @pause15Min.
  ///
  /// In zh, this message translates to:
  /// **'暂停 15 分钟'**
  String get pause15Min;

  /// No description provided for @oneHour.
  ///
  /// In zh, this message translates to:
  /// **'1 小时'**
  String get oneHour;

  /// No description provided for @pause1Hour.
  ///
  /// In zh, this message translates to:
  /// **'暂停 1 小时'**
  String get pause1Hour;

  /// No description provided for @linkScanning.
  ///
  /// In zh, this message translates to:
  /// **'正在找录音设备'**
  String get linkScanning;

  /// No description provided for @linkScanningName.
  ///
  /// In zh, this message translates to:
  /// **'正在找 {name}'**
  String linkScanningName(Object name);

  /// No description provided for @linkBluetoothOff.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙已关闭'**
  String get linkBluetoothOff;

  /// No description provided for @linkNoPermission.
  ///
  /// In zh, this message translates to:
  /// **'没有蓝牙权限：在 设置 › AllDayRec 里允许蓝牙'**
  String get linkNoPermission;

  /// No description provided for @linkUnbound.
  ///
  /// In zh, this message translates to:
  /// **'未绑定录音设备'**
  String get linkUnbound;

  /// No description provided for @linkKicked.
  ///
  /// In zh, this message translates to:
  /// **'配对已失效（设备可能被重置或被其他手机绑定）：在「录音设备」页重新添加'**
  String get linkKicked;

  /// No description provided for @linkElsewhere.
  ///
  /// In zh, this message translates to:
  /// **'{name} 正连着其他手机'**
  String linkElsewhere(Object name);

  /// No description provided for @linkBluetoothNotOn.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙未打开，{s} 秒后重试'**
  String linkBluetoothNotOn(Object s);

  /// No description provided for @linkScanFailed.
  ///
  /// In zh, this message translates to:
  /// **'扫描失败 {err}，{s} 秒后重试'**
  String linkScanFailed(Object err, Object s);

  /// No description provided for @linkConnectFailed.
  ///
  /// In zh, this message translates to:
  /// **'连接失败，{s} 秒后重试'**
  String linkConnectFailed(Object s);

  /// No description provided for @linkAway.
  ///
  /// In zh, this message translates to:
  /// **'录音设备不在附近，它在离线录音，回来后自动补传'**
  String get linkAway;

  /// No description provided for @linkAwaySince.
  ///
  /// In zh, this message translates to:
  /// **'录音设备不在附近，它在离线录音（最后连接 {time}），回来后自动补传'**
  String linkAwaySince(Object time);

  /// No description provided for @linkConnecting.
  ///
  /// In zh, this message translates to:
  /// **'正在连接录音设备'**
  String get linkConnecting;

  /// No description provided for @linkStalePairing.
  ///
  /// In zh, this message translates to:
  /// **'这台 iPhone 还留着与 {name} 的旧配对：到 设置 › 蓝牙 › {name} › 忽略此设备，再回来（30 秒后自动重试）'**
  String linkStalePairing(Object name);

  /// No description provided for @linkMtu.
  ///
  /// In zh, this message translates to:
  /// **'正在连接…'**
  String get linkMtu;

  /// No description provided for @linkPairing.
  ///
  /// In zh, this message translates to:
  /// **'正在配对'**
  String get linkPairing;

  /// No description provided for @linkPairingDialog.
  ///
  /// In zh, this message translates to:
  /// **'正在配对：在弹出的对话框里点「配对」'**
  String get linkPairingDialog;

  /// No description provided for @linkEncrypting.
  ///
  /// In zh, this message translates to:
  /// **'正在建立加密连接'**
  String get linkEncrypting;

  /// No description provided for @linkPairingFailed.
  ///
  /// In zh, this message translates to:
  /// **'配对没有完成，30 秒后重试'**
  String get linkPairingFailed;

  /// No description provided for @linkServices.
  ///
  /// In zh, this message translates to:
  /// **'读取设备服务'**
  String get linkServices;

  /// No description provided for @linkClock.
  ///
  /// In zh, this message translates to:
  /// **'给设备对时'**
  String get linkClock;

  /// No description provided for @linkStatus.
  ///
  /// In zh, this message translates to:
  /// **'读取设备状态'**
  String get linkStatus;

  /// No description provided for @linkJoining.
  ///
  /// In zh, this message translates to:
  /// **'正在接上实时'**
  String get linkJoining;

  /// No description provided for @linkConnected.
  ///
  /// In zh, this message translates to:
  /// **'已连接 · 实时上传'**
  String get linkConnected;

  /// No description provided for @linkBeanIdle.
  ///
  /// In zh, this message translates to:
  /// **'录音豆已连上 · 没在录音'**
  String get linkBeanIdle;

  /// No description provided for @linkBeanWifi.
  ///
  /// In zh, this message translates to:
  /// **'Wi-Fi 快传中'**
  String get linkBeanWifi;

  /// No description provided for @beanVendorBound.
  ///
  /// In zh, this message translates to:
  /// **'已绑定厂商 App'**
  String get beanVendorBound;

  /// No description provided for @beanVendorNotBound.
  ///
  /// In zh, this message translates to:
  /// **'未绑定厂商 App'**
  String get beanVendorNotBound;

  /// No description provided for @beanControls.
  ///
  /// In zh, this message translates to:
  /// **'录音豆控制'**
  String get beanControls;

  /// No description provided for @beanStop.
  ///
  /// In zh, this message translates to:
  /// **'停止录音'**
  String get beanStop;

  /// No description provided for @beanPauseHint.
  ///
  /// In zh, this message translates to:
  /// **'暂停到时自动继续。停止录音后开始补传，不会自动开录。'**
  String get beanPauseHint;

  /// No description provided for @beanNeedsLink.
  ///
  /// In zh, this message translates to:
  /// **'连上录音豆后才能控制录音。'**
  String get beanNeedsLink;

  /// No description provided for @beanStorageTile.
  ///
  /// In zh, this message translates to:
  /// **'读不到'**
  String get beanStorageTile;

  /// No description provided for @beanNoStorage.
  ///
  /// In zh, this message translates to:
  /// **'录音豆读不到自己的存储，现在录不了音。断开后重连，或放进充电仓充一会儿再试。'**
  String get beanNoStorage;

  /// No description provided for @beanControlFailed.
  ///
  /// In zh, this message translates to:
  /// **'未确认操作成功，请查看录音豆状态后再试。'**
  String get beanControlFailed;

  /// No description provided for @beanRecorderHelp.
  ///
  /// In zh, this message translates to:
  /// **'用下方按钮或录音豆按键控制录音。连接、重连和 Wi‑Fi 快传结束都不改变录音状态。停止只结束录音，蓝牙保持连接，旧录音自动补传。暂停到时自动继续，期间点停止会取消计时。服务端收全的文件会从豆子上删掉。'**
  String get beanRecorderHelp;

  /// No description provided for @beanFetching.
  ///
  /// In zh, this message translates to:
  /// **'正在取回录音豆里的录音'**
  String get beanFetching;

  /// No description provided for @beanSyncHelp.
  ///
  /// In zh, this message translates to:
  /// **'只取这台手机还没有的部分'**
  String get beanSyncHelp;

  /// No description provided for @beanWifi.
  ///
  /// In zh, this message translates to:
  /// **'Wi‑Fi 快传'**
  String get beanWifi;

  /// No description provided for @beanWifiSub.
  ///
  /// In zh, this message translates to:
  /// **'停录后可用，期间留在这个页面'**
  String get beanWifiSub;

  /// No description provided for @beanWifiRecording.
  ///
  /// In zh, this message translates to:
  /// **'录音豆正在录音，先停止录音，再点 Wi‑Fi 快传'**
  String get beanWifiRecording;

  /// No description provided for @beanWifiPhoneOff.
  ///
  /// In zh, this message translates to:
  /// **'手机 Wi‑Fi 没开：打开后再点一次 Wi‑Fi 快传'**
  String get beanWifiPhoneOff;

  /// No description provided for @beanWifiAsked.
  ///
  /// In zh, this message translates to:
  /// **'已请求 Wi‑Fi 快传，当前传输停下后开始'**
  String get beanWifiAsked;

  /// No description provided for @beanWifiAskedVpn.
  ///
  /// In zh, this message translates to:
  /// **'已请求 Wi‑Fi 快传。检测到 VPN，快传可能失败，可临时关闭'**
  String get beanWifiAskedVpn;

  /// No description provided for @beanWifiPermission.
  ///
  /// In zh, this message translates to:
  /// **'Wi‑Fi 快传要「附近的设备」权限：允许后再点一次（拒绝过的话到系统设置里打开）'**
  String get beanWifiPermission;

  /// No description provided for @beanWifiLowBattery.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没开始：豆子电量 {battery}%，低于 30% 时它不开热点；充到 30% 以上再点'**
  String beanWifiLowBattery(Object battery);

  /// No description provided for @beanWifiGone.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没开始：录音豆断开了；连回来后再点一次'**
  String get beanWifiGone;

  /// No description provided for @beanWifiNoHotspot.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：没等到豆子的热点，已接着用蓝牙'**
  String get beanWifiNoHotspot;

  /// No description provided for @beanWifiNoBle.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传停在等蓝牙：豆子 3 分钟没连回来。请把豆子放到手机旁并确认它开着；另一台手机连着它的话，先关掉那台的蓝牙。连回后会接着用蓝牙同步'**
  String get beanWifiNoBle;

  /// No description provided for @beanWifiDenied.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：手机问要不要加入豆子的网络时点了取消'**
  String get beanWifiDenied;

  /// No description provided for @beanWifiUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：手机问要不要加入豆子的网络时点了取消，或没找到豆子的热点；已回到蓝牙，可以再点一次'**
  String get beanWifiUnavailable;

  /// No description provided for @beanWifiBackground.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：App 不在前台，手机不让加入热点；快传期间留在这个页面'**
  String get beanWifiBackground;

  /// No description provided for @beanWifiLeft.
  ///
  /// In zh, this message translates to:
  /// **'App 进入后台，快传已结束。蓝牙连回后照常补传，需要快传可再点一次。'**
  String get beanWifiLeft;

  /// No description provided for @beanWifiNoJoin.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：手机试了 4 次都没连上豆子的热点，已回到蓝牙，可以再点一次'**
  String get beanWifiNoJoin;

  /// No description provided for @beanWifiJoinLate.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：系统问要不要加入时点晚了，豆子换了 3 次新热点也没加入；已回到蓝牙。再点一次，弹框出来就马上点「加入」'**
  String get beanWifiJoinLate;

  /// No description provided for @beanWifiNoAsk.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：iPhone 没问要不要加入，也没连上豆子的热点；已回到蓝牙。到设置 → Wi‑Fi 里关掉再打开，再点一次'**
  String get beanWifiNoAsk;

  /// No description provided for @beanWifiNoSocket.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：手机连上了豆子的热点，但连不上豆子；开着 VPN 的话先关掉再试'**
  String get beanWifiNoSocket;

  /// No description provided for @beanWifiNoAnswer.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：豆子没回应传输请求，已回到蓝牙'**
  String get beanWifiNoAnswer;

  /// No description provided for @beanWifiBusy.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：豆子一直说在忙，没开始传，已回到蓝牙'**
  String get beanWifiBusy;

  /// No description provided for @beanWifiNoUnits.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：豆子应了传输请求，但 30 s 没发来录音，已回到蓝牙'**
  String get beanWifiNoUnits;

  /// No description provided for @beanWifiJoinTimeout.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成：连接录音豆热点超时，已回到蓝牙'**
  String get beanWifiJoinTimeout;

  /// No description provided for @beanWifiFailed.
  ///
  /// In zh, this message translates to:
  /// **'上次 Wi‑Fi 快传没成（{detail}），已回到蓝牙'**
  String beanWifiFailed(Object detail);

  /// No description provided for @wifiStepAsked.
  ///
  /// In zh, this message translates to:
  /// **'正在准备 Wi‑Fi 快传，加入热点前请先别离开 App…'**
  String get wifiStepAsked;

  /// No description provided for @wifiStepAndroidPrompt.
  ///
  /// In zh, this message translates to:
  /// **'正在连接录音豆的 Wi‑Fi，请留在 App 里，系统弹窗一出现就点「连接」。'**
  String get wifiStepAndroidPrompt;

  /// No description provided for @wifiStepAndroidReopen.
  ///
  /// In zh, this message translates to:
  /// **'正在重开热点（第 {n}/{total} 次），系统弹窗一出现就点「连接」。'**
  String wifiStepAndroidReopen(Object n, Object total);

  /// No description provided for @wifiStepHotspot.
  ///
  /// In zh, this message translates to:
  /// **'正在让录音豆开热点，加入前请先别离开 App…'**
  String get wifiStepHotspot;

  /// No description provided for @wifiStepJoin.
  ///
  /// In zh, this message translates to:
  /// **'正在加入录音豆的 Wi‑Fi（请在系统弹窗点加入，先别离开 App）…'**
  String get wifiStepJoin;

  /// No description provided for @wifiStepJoinAgain.
  ///
  /// In zh, this message translates to:
  /// **'正在加入录音豆的 Wi‑Fi，请先别离开 App…（第 {n} 次）'**
  String wifiStepJoinAgain(Object n);

  /// No description provided for @wifiStepSocket.
  ///
  /// In zh, this message translates to:
  /// **'正在连接录音豆…'**
  String get wifiStepSocket;

  /// No description provided for @wifiStepSocketAgain.
  ///
  /// In zh, this message translates to:
  /// **'正在连接录音豆…（第 {n} 次）'**
  String wifiStepSocketAgain(Object n);

  /// No description provided for @wifiStepTransfer.
  ///
  /// In zh, this message translates to:
  /// **'正在传输'**
  String get wifiStepTransfer;

  /// No description provided for @wifiStepBack.
  ///
  /// In zh, this message translates to:
  /// **'正在连回蓝牙…'**
  String get wifiStepBack;

  /// No description provided for @wifiStepReopen.
  ///
  /// In zh, this message translates to:
  /// **'正在让录音豆换个新热点（第 {n}/{total} 次），系统问要不要加入时请马上点「加入」…'**
  String wifiStepReopen(Object n, Object total);

  /// No description provided for @wifiStepReopened.
  ///
  /// In zh, this message translates to:
  /// **'第 {n} 次重开'**
  String wifiStepReopened(Object n);

  /// No description provided for @wifiStepOf.
  ///
  /// In zh, this message translates to:
  /// **'第 {n}/{total} 步'**
  String wifiStepOf(Object n, Object total);

  /// No description provided for @wifiEndAll.
  ///
  /// In zh, this message translates to:
  /// **'传完了：{audio}录音，用时 {took}'**
  String wifiEndAll(Object audio, Object took);

  /// No description provided for @wifiEndPart.
  ///
  /// In zh, this message translates to:
  /// **'停在半路：取回 {audio}录音，用时 {took}；剩下的由蓝牙接着取'**
  String wifiEndPart(Object audio, Object took);

  /// No description provided for @wifiEndReopens.
  ///
  /// In zh, this message translates to:
  /// **'热点重开了 {n} 次：Wi‑Fi 传了 {audio}录音，用时 {took}；剩下的改用蓝牙'**
  String wifiEndReopens(Object n, Object audio, Object took);

  /// No description provided for @wifiEndNone.
  ///
  /// In zh, this message translates to:
  /// **'录音都在手机上了，不用快传'**
  String get wifiEndNone;

  /// No description provided for @wifiEndFail.
  ///
  /// In zh, this message translates to:
  /// **'Wi‑Fi 快传没成，已回到蓝牙'**
  String get wifiEndFail;

  /// No description provided for @beanRemoveAfterSync.
  ///
  /// In zh, this message translates to:
  /// **'正在取回录音豆里的录音，取完再移除'**
  String get beanRemoveAfterSync;

  /// No description provided for @linkError.
  ///
  /// In zh, this message translates to:
  /// **'录音设备出错：{detail}'**
  String linkError(Object detail);

  /// No description provided for @lastSynced.
  ///
  /// In zh, this message translates to:
  /// **'{time} 补传录音设备的录音 {kb} KB'**
  String lastSynced(Object time, Object kb);

  /// No description provided for @noteRejected.
  ///
  /// In zh, this message translates to:
  /// **'服务端无法解码，已在手机上单独保留'**
  String get noteRejected;

  /// No description provided for @noteUploadFailed.
  ///
  /// In zh, this message translates to:
  /// **'上传失败 {detail}'**
  String noteUploadFailed(Object detail);

  /// No description provided for @noteUploadRefused.
  ///
  /// In zh, this message translates to:
  /// **'服务器暂时拒绝了上传，已暂停；未上传的录音仍保存在手机上。检查服务器地址并保存后立即重试'**
  String get noteUploadRefused;

  /// No description provided for @noteUploadForbidden.
  ///
  /// In zh, this message translates to:
  /// **'当前账号没有上传权限，上传已暂停；未上传的录音仍保存在手机上'**
  String get noteUploadForbidden;

  /// No description provided for @noteUploadUnauthorized.
  ///
  /// In zh, this message translates to:
  /// **'上传已暂停，未上传的录音仍保存在手机上。请重新登录原账号后继续上传。'**
  String get noteUploadUnauthorized;

  /// No description provided for @noteUploadUnauthorizedManaged.
  ///
  /// In zh, this message translates to:
  /// **'上传已暂停，未上传的录音仍保存在手机上。请重新登录原账号后继续上传。'**
  String get noteUploadUnauthorizedManaged;

  /// No description provided for @reSignInAction.
  ///
  /// In zh, this message translates to:
  /// **'重新登录'**
  String get reSignInAction;

  /// No description provided for @viewPendingAction.
  ///
  /// In zh, this message translates to:
  /// **'查看待传'**
  String get viewPendingAction;

  /// No description provided for @identityChangedBanner.
  ///
  /// In zh, this message translates to:
  /// **'当前连接的服务器账号发生变化，上传已暂停，未上传的录音仍保存在手机上。请重新登录确认'**
  String get identityChangedBanner;

  /// No description provided for @reSignInInvalidCredential.
  ///
  /// In zh, this message translates to:
  /// **'登录验证未通过，请重新扫码或核对连接信息；未上传的录音仍保存在手机上'**
  String get reSignInInvalidCredential;

  /// No description provided for @reSignInForbidden.
  ///
  /// In zh, this message translates to:
  /// **'这个账号没有上传权限，当前连接未更改；未上传的录音仍保存在手机上'**
  String get reSignInForbidden;

  /// No description provided for @reSignInRetryLater.
  ///
  /// In zh, this message translates to:
  /// **'暂时无法验证登录，请稍后重试；未上传的录音仍保存在手机上'**
  String get reSignInRetryLater;

  /// No description provided for @noteEndFailed.
  ///
  /// In zh, this message translates to:
  /// **'结束信号失败 {detail}'**
  String noteEndFailed(Object detail);

  /// No description provided for @noteArchiveFailed.
  ///
  /// In zh, this message translates to:
  /// **'归档失败 {detail}'**
  String noteArchiveFailed(Object detail);

  /// No description provided for @noteKilled.
  ///
  /// In zh, this message translates to:
  /// **'上次录音被系统终止，未传的 {count} 块正在补传，需要手动重新开始'**
  String noteKilled(Object count);

  /// No description provided for @micInterrupted.
  ///
  /// In zh, this message translates to:
  /// **'{time} 起被系统中断，等待恢复'**
  String micInterrupted(Object time);

  /// No description provided for @micRouteFailed.
  ///
  /// In zh, this message translates to:
  /// **'{time} 起没有录音：切换输入后恢复失败（{detail}），回到前台时重试'**
  String micRouteFailed(Object time, Object detail);

  /// No description provided for @micResumeFailed.
  ///
  /// In zh, this message translates to:
  /// **'{time} 起没有录音：中断后恢复失败（{detail}），回到前台时重试'**
  String micResumeFailed(Object time, Object detail);

  /// No description provided for @dfuPreparing.
  ///
  /// In zh, this message translates to:
  /// **'准备升级'**
  String get dfuPreparing;

  /// No description provided for @dfuRebooting.
  ///
  /// In zh, this message translates to:
  /// **'录音设备重启进入升级模式'**
  String get dfuRebooting;

  /// No description provided for @dfuStarting.
  ///
  /// In zh, this message translates to:
  /// **'开始升级'**
  String get dfuStarting;

  /// No description provided for @dfuProgress.
  ///
  /// In zh, this message translates to:
  /// **'升级中 {pct}% · {kbps} KB/s'**
  String dfuProgress(Object pct, Object kbps);

  /// No description provided for @dfuDone.
  ///
  /// In zh, this message translates to:
  /// **'升级完成，录音设备已重启'**
  String get dfuDone;

  /// No description provided for @dfuAborted.
  ///
  /// In zh, this message translates to:
  /// **'升级已取消'**
  String get dfuAborted;

  /// No description provided for @dfuFailed.
  ///
  /// In zh, this message translates to:
  /// **'升级失败：{why}（录音设备还在就再试一次，不见了就请连接电脑按官网教程通过 USB 恢复）'**
  String dfuFailed(Object why);

  /// No description provided for @dfuNoBluetooth.
  ///
  /// In zh, this message translates to:
  /// **'蓝牙不可用'**
  String get dfuNoBluetooth;

  /// No description provided for @dfuUnknown.
  ///
  /// In zh, this message translates to:
  /// **'这台 iPhone 不认识录音设备'**
  String get dfuUnknown;

  /// No description provided for @dfuNoConnect.
  ///
  /// In zh, this message translates to:
  /// **'连不上录音设备'**
  String get dfuNoConnect;

  /// No description provided for @dfuNoService.
  ///
  /// In zh, this message translates to:
  /// **'录音设备上没有升级服务'**
  String get dfuNoService;

  /// No description provided for @dfuNoReboot.
  ///
  /// In zh, this message translates to:
  /// **'录音设备没有重启'**
  String get dfuNoReboot;

  /// No description provided for @dfuRefused.
  ///
  /// In zh, this message translates to:
  /// **'录音设备拒绝进入升级模式（{detail}）'**
  String dfuRefused(Object detail);

  /// No description provided for @dfuDropped.
  ///
  /// In zh, this message translates to:
  /// **'录音设备断开了'**
  String get dfuDropped;

  /// No description provided for @dfuNoBootloader.
  ///
  /// In zh, this message translates to:
  /// **'录音设备没有进入升级模式'**
  String get dfuNoBootloader;

  /// No description provided for @errPermission.
  ///
  /// In zh, this message translates to:
  /// **'允许蓝牙权限后再点开始'**
  String get errPermission;

  /// No description provided for @errNotStarted.
  ///
  /// In zh, this message translates to:
  /// **'先开始录音，连上录音设备'**
  String get errNotStarted;

  /// No description provided for @errNotConnected.
  ///
  /// In zh, this message translates to:
  /// **'录音设备没连上'**
  String get errNotConnected;

  /// No description provided for @errListen.
  ///
  /// In zh, this message translates to:
  /// **'没法播放：{detail}'**
  String errListen(Object detail);

  /// No description provided for @errUpdating.
  ///
  /// In zh, this message translates to:
  /// **'正在升级'**
  String get errUpdating;

  /// No description provided for @errLinked.
  ///
  /// In zh, this message translates to:
  /// **'录音设备的连接还没断开，稍后再试'**
  String get errLinked;

  /// No description provided for @errNoModel.
  ///
  /// In zh, this message translates to:
  /// **'还没连上过录音设备，不知道它的型号'**
  String get errNoModel;

  /// No description provided for @errModel.
  ///
  /// In zh, this message translates to:
  /// **'这个固件是 {want} 的，录音设备是 {model}，不能刷'**
  String errModel(Object want, Object model);

  /// No description provided for @errSame.
  ///
  /// In zh, this message translates to:
  /// **'录音设备已经是 {version}，不用再升级'**
  String errSame(Object version);

  /// No description provided for @errLowBattery.
  ///
  /// In zh, this message translates to:
  /// **'录音设备电量过低（现在 {battery}%），需至少 {min}%（3.65 V）或充电后再升级'**
  String errLowBattery(Object battery, Object min);

  /// No description provided for @errLowBatteryMv.
  ///
  /// In zh, this message translates to:
  /// **'录音设备电压过低（现在 {volts} V），需至少 {minVolts} V 或充电后再升级'**
  String errLowBatteryMv(Object volts, Object minVolts);

  /// No description provided for @errLowBatteryUnknown.
  ///
  /// In zh, this message translates to:
  /// **'录音设备电量过低，需至少 {min}%（3.65 V）或充电后再升级'**
  String errLowBatteryUnknown(Object min);

  /// No description provided for @errSha256.
  ///
  /// In zh, this message translates to:
  /// **'固件下载不完整，再试一次'**
  String get errSha256;

  /// No description provided for @errTransportMismatch.
  ///
  /// In zh, this message translates to:
  /// **'当前固件包不适用于这台设备，请刷新后重试'**
  String get errTransportMismatch;

  /// No description provided for @errZip.
  ///
  /// In zh, this message translates to:
  /// **'固件包打不开：{detail}'**
  String errZip(Object detail);

  /// No description provided for @beanBehind.
  ///
  /// In zh, this message translates to:
  /// **'豆子上还有 {time}没传到手机'**
  String beanBehind(Object time);

  /// No description provided for @beanHeldLive.
  ///
  /// In zh, this message translates to:
  /// **'实时页开着，关掉后自动补'**
  String get beanHeldLive;

  /// No description provided for @beanHeldRecording.
  ///
  /// In zh, this message translates to:
  /// **'豆子停录后补'**
  String get beanHeldRecording;

  /// No description provided for @beanStuck.
  ///
  /// In zh, this message translates to:
  /// **'有文件读不出来，明天再试'**
  String get beanStuck;

  /// No description provided for @beanEta.
  ///
  /// In zh, this message translates to:
  /// **'补完约 {time}'**
  String beanEta(Object time);

  /// No description provided for @consentTitle.
  ///
  /// In zh, this message translates to:
  /// **'欢迎使用 AllDayRec'**
  String get consentTitle;

  /// No description provided for @consentOpenSource.
  ///
  /// In zh, this message translates to:
  /// **'免费开源的非商业项目，没有广告，代码公开可查。'**
  String get consentOpenSource;

  /// No description provided for @consentNoCollection.
  ///
  /// In zh, this message translates to:
  /// **'开发者不收集你的录音、文字和使用数据。'**
  String get consentNoCollection;

  /// No description provided for @setupMachine.
  ///
  /// In zh, this message translates to:
  /// **'准备一台能运行 Docker 的机器，家里的电脑、NAS 或云服务器都可以。'**
  String get setupMachine;

  /// No description provided for @setupKey.
  ///
  /// In zh, this message translates to:
  /// **'照着教程搭建，大约 15 分钟。教程用阿里云百炼做转写和总结，需要你自己的 API key，费用由阿里云收取。'**
  String get setupKey;

  /// No description provided for @viewSource.
  ///
  /// In zh, this message translates to:
  /// **'免费开源 · 查看源码'**
  String get viewSource;

  /// No description provided for @consentServer.
  ///
  /// In zh, this message translates to:
  /// **'使用前需要一台自己的服务器，录音和运行日志只发到你连接的服务器。'**
  String get consentServer;

  /// No description provided for @consentEngines.
  ///
  /// In zh, this message translates to:
  /// **'服务器可能使用第三方服务转写音频、分析文本。'**
  String get consentEngines;

  /// No description provided for @consentBackground.
  ///
  /// In zh, this message translates to:
  /// **'录音会在后台和锁屏时继续，直到手动停止。'**
  String get consentBackground;

  /// No description provided for @consentPeople.
  ///
  /// In zh, this message translates to:
  /// **'录音前，请先告知在场人员。'**
  String get consentPeople;

  /// No description provided for @consentAgree.
  ///
  /// In zh, this message translates to:
  /// **'同意并继续'**
  String get consentAgree;

  /// No description provided for @privacyPolicy.
  ///
  /// In zh, this message translates to:
  /// **'隐私政策'**
  String get privacyPolicy;

  /// No description provided for @privacyPolicyUrl.
  ///
  /// In zh, this message translates to:
  /// **'https://alldayrec.suyiiyii.top/reference/app-privacy.html'**
  String get privacyPolicyUrl;

  /// No description provided for @micDisclosureTitle.
  ///
  /// In zh, this message translates to:
  /// **'麦克风权限'**
  String get micDisclosureTitle;

  /// No description provided for @micDisclosureBody.
  ///
  /// In zh, this message translates to:
  /// **'AllDayRec 使用麦克风录音。录音会在后台和锁屏时继续，直到手动停止。音频仅发送至你连接的服务器。'**
  String get micDisclosureBody;

  /// No description provided for @micDisclosureGo.
  ///
  /// In zh, this message translates to:
  /// **'继续'**
  String get micDisclosureGo;

  /// No description provided for @notNow.
  ///
  /// In zh, this message translates to:
  /// **'暂不'**
  String get notNow;

  /// No description provided for @debugBanner.
  ///
  /// In zh, this message translates to:
  /// **'调试中 · 口令 {token} · 端口 {port} · {until} 自动关闭'**
  String debugBanner(String token, int port, String until);

  /// No description provided for @debugStop.
  ///
  /// In zh, this message translates to:
  /// **'关闭'**
  String get debugStop;

  /// No description provided for @debugTitle.
  ///
  /// In zh, this message translates to:
  /// **'打开调试接口？'**
  String get debugTitle;

  /// No description provided for @debugBody.
  ///
  /// In zh, this message translates to:
  /// **'电脑经 USB 连着这台手机时，电脑上的 Agent 可以操控 App 和录音豆：读文件、开关热点、开始和停止录音、删豆子上的文件、解除绑定。只在这台手机本机上监听，要用屏幕上显示的口令；{hours} 小时后自动关闭。'**
  String debugBody(int hours);

  /// No description provided for @debugTurnOn.
  ///
  /// In zh, this message translates to:
  /// **'打开'**
  String get debugTurnOn;

  /// No description provided for @audioGenerating.
  ///
  /// In zh, this message translates to:
  /// **'服务器正在生成音频…（已等 {seconds} 秒）'**
  String audioGenerating(Object seconds);

  /// No description provided for @audioDownloadingTotal.
  ///
  /// In zh, this message translates to:
  /// **'下载中 {mb} / {total} MB（{pct}%）'**
  String audioDownloadingTotal(Object mb, Object total, Object pct);

  /// No description provided for @audioDownloadingOnly.
  ///
  /// In zh, this message translates to:
  /// **'下载中 {mb} MB'**
  String audioDownloadingOnly(Object mb);

  /// No description provided for @audioTooLong.
  ///
  /// In zh, this message translates to:
  /// **'对话太长，超过 3 小时的不能导出音频'**
  String get audioTooLong;

  /// No description provided for @audioFailed.
  ///
  /// In zh, this message translates to:
  /// **'没能导出音频，稍后再试'**
  String get audioFailed;

  /// No description provided for @findRecorders.
  ///
  /// In zh, this message translates to:
  /// **'查找附近其他设备'**
  String get findRecorders;

  /// No description provided for @findNearbyRecorders.
  ///
  /// In zh, this message translates to:
  /// **'查找附近设备'**
  String get findNearbyRecorders;

  /// No description provided for @findRecordersSub.
  ///
  /// In zh, this message translates to:
  /// **'列出附近设备，点响定位并设置别名'**
  String get findRecordersSub;

  /// No description provided for @findRecordersHelp.
  ///
  /// In zh, this message translates to:
  /// **'列出附近扫描到的LR录音豆。当前已连接或未绑定的设备可点「响一下」蜂鸣并红绿爆闪；已被他人绑定的设备不能从外部点响。支持设置别名方便区分。'**
  String get findRecordersHelp;

  /// No description provided for @findBoundOther.
  ///
  /// In zh, this message translates to:
  /// **'已被其他设备绑定，无法点响'**
  String get findBoundOther;

  /// No description provided for @findBoundDisconnected.
  ///
  /// In zh, this message translates to:
  /// **'当前未连接，连上本机后可点响'**
  String get findBoundDisconnected;

  /// No description provided for @findRing.
  ///
  /// In zh, this message translates to:
  /// **'响一下'**
  String get findRing;

  /// No description provided for @findStop.
  ///
  /// In zh, this message translates to:
  /// **'停止'**
  String get findStop;

  /// No description provided for @findRinging.
  ///
  /// In zh, this message translates to:
  /// **'响铃中 {seconds}s'**
  String findRinging(int seconds);

  /// No description provided for @findConnecting.
  ///
  /// In zh, this message translates to:
  /// **'触发中…'**
  String get findConnecting;

  /// No description provided for @findCurrentBound.
  ///
  /// In zh, this message translates to:
  /// **'当前绑定'**
  String get findCurrentBound;

  /// No description provided for @findConnectedHere.
  ///
  /// In zh, this message translates to:
  /// **'当前已连接'**
  String get findConnectedHere;

  /// No description provided for @findRecorderAction.
  ///
  /// In zh, this message translates to:
  /// **'让设备响一下'**
  String get findRecorderAction;

  /// No description provided for @findRecorderSub.
  ///
  /// In zh, this message translates to:
  /// **'蜂鸣并红绿爆闪，按豆子按键也可立即静音'**
  String get findRecorderSub;

  /// No description provided for @aliasEdit.
  ///
  /// In zh, this message translates to:
  /// **'设置别名'**
  String get aliasEdit;

  /// No description provided for @aliasHint.
  ///
  /// In zh, this message translates to:
  /// **'例如：04号-黑色自用（留空则清除）'**
  String get aliasHint;

  /// No description provided for @aliasClear.
  ///
  /// In zh, this message translates to:
  /// **'清除'**
  String get aliasClear;

  /// No description provided for @aliasSaved.
  ///
  /// In zh, this message translates to:
  /// **'已更新别名'**
  String get aliasSaved;

  /// No description provided for @errFindUnsupported.
  ///
  /// In zh, this message translates to:
  /// **'这台设备的固件暂不支持响铃，请先升级固件'**
  String get errFindUnsupported;

  /// No description provided for @errFindNotFound.
  ///
  /// In zh, this message translates to:
  /// **'附近未找到该设备，请靠近后重试'**
  String get errFindNotFound;

  /// No description provided for @errFindConnectFailed.
  ///
  /// In zh, this message translates to:
  /// **'无法连接该设备，可能已连着其他手机或距离较远'**
  String get errFindConnectFailed;

  /// No description provided for @errFindTimeout.
  ///
  /// In zh, this message translates to:
  /// **'连接超时，请靠近设备后重试'**
  String get errFindTimeout;

  /// No description provided for @errFindWriteFailed.
  ///
  /// In zh, this message translates to:
  /// **'发送指令失败，请重试'**
  String get errFindWriteFailed;

  /// No description provided for @errFindBluetoothOff.
  ///
  /// In zh, this message translates to:
  /// **'请先打开手机蓝牙'**
  String get errFindBluetoothOff;

  /// No description provided for @beanBleSlowTitle.
  ///
  /// In zh, this message translates to:
  /// **'当前蓝牙传输较慢'**
  String get beanBleSlowTitle;

  /// No description provided for @beanBleSlowBody.
  ///
  /// In zh, this message translates to:
  /// **'常见于 Apple Watch 或无线 CarPlay 同时连接。可尝试将 Apple Watch 开飞行模式 10 秒后关闭，或改用有线 CarPlay。'**
  String get beanBleSlowBody;

  /// No description provided for @beanBleSlowRecordingTip.
  ///
  /// In zh, this message translates to:
  /// **'停录后可用 Wi‑Fi 快传补齐积压。'**
  String get beanBleSlowRecordingTip;

  /// No description provided for @beanBleSlowWifiCta.
  ///
  /// In zh, this message translates to:
  /// **'Wi‑Fi 快传'**
  String get beanBleSlowWifiCta;

  /// No description provided for @beanBleSlowDismiss.
  ///
  /// In zh, this message translates to:
  /// **'知道了'**
  String get beanBleSlowDismiss;

  /// No description provided for @retry.
  ///
  /// In zh, this message translates to:
  /// **'重试'**
  String get retry;

  /// No description provided for @beanBleSlowReconnectCta.
  ///
  /// In zh, this message translates to:
  /// **'尝试重新连接'**
  String get beanBleSlowReconnectCta;

  /// No description provided for @beanBleSlowReconnectCooldown.
  ///
  /// In zh, this message translates to:
  /// **'重新连接（{seconds}s）'**
  String beanBleSlowReconnectCooldown(int seconds);

  /// No description provided for @beanBleSlowReconnectAsked.
  ///
  /// In zh, this message translates to:
  /// **'已断开蓝牙，约 15–25 秒后重新连接'**
  String get beanBleSlowReconnectAsked;

  /// No description provided for @beanBleSlowReconnectCooldownTip.
  ///
  /// In zh, this message translates to:
  /// **'刚尝试过重新连接，请稍等约 1 分钟后再试'**
  String get beanBleSlowReconnectCooldownTip;

  /// No description provided for @beanBleSlowReconnectBusy.
  ///
  /// In zh, this message translates to:
  /// **'当前正在快传或升级固件，暂不重新连接'**
  String get beanBleSlowReconnectBusy;

  /// No description provided for @beanBleSlowReconnectNotConnected.
  ///
  /// In zh, this message translates to:
  /// **'录音豆当前未连接，无需重新连接'**
  String get beanBleSlowReconnectNotConnected;

  /// No description provided for @micResumingTitle.
  ///
  /// In zh, this message translates to:
  /// **'正在恢复手机麦克风录音…'**
  String get micResumingTitle;

  /// No description provided for @micResumingBody.
  ///
  /// In zh, this message translates to:
  /// **'正在自动重新激活麦克风，请稍候。'**
  String get micResumingBody;

  /// No description provided for @micInterruptedBannerTitle.
  ///
  /// In zh, this message translates to:
  /// **'录音已被打断暂停'**
  String get micInterruptedBannerTitle;

  /// No description provided for @micKilledBannerTitle.
  ///
  /// In zh, this message translates to:
  /// **'上次录音被系统中断'**
  String get micKilledBannerTitle;

  /// No description provided for @micKilledBody.
  ///
  /// In zh, this message translates to:
  /// **'App 在后台被系统回收，未能自动恢复录音，点击即可一键续录。'**
  String get micKilledBody;

  /// No description provided for @micKilledPermissionBody.
  ///
  /// In zh, this message translates to:
  /// **'重新打开 App 后未能自动续录，请确认麦克风权限后点击续录。'**
  String get micKilledPermissionBody;

  /// No description provided for @micResumeNow.
  ///
  /// In zh, this message translates to:
  /// **'一键续录'**
  String get micResumeNow;

  /// No description provided for @audioRetentionTitle.
  ///
  /// In zh, this message translates to:
  /// **'原音留存策略'**
  String get audioRetentionTitle;

  /// No description provided for @audioRetentionSub.
  ///
  /// In zh, this message translates to:
  /// **'控制原始录音在服务器上的保留时长，不影响文字转写与摘要。'**
  String get audioRetentionSub;

  /// No description provided for @audioRetentionForever.
  ///
  /// In zh, this message translates to:
  /// **'永久'**
  String get audioRetentionForever;

  /// No description provided for @audioRetentionDays.
  ///
  /// In zh, this message translates to:
  /// **'{days} 天'**
  String audioRetentionDays(int days);

  /// No description provided for @audioRetentionZero.
  ///
  /// In zh, this message translates to:
  /// **'0 天（不留原音）'**
  String get audioRetentionZero;

  /// No description provided for @audioRetentionSaved.
  ///
  /// In zh, this message translates to:
  /// **'已更新原音留存策略'**
  String get audioRetentionSaved;

  /// No description provided for @audioRetentionFailed.
  ///
  /// In zh, this message translates to:
  /// **'更新原音留存策略失败，请稍后重试'**
  String get audioRetentionFailed;

  /// No description provided for @clearVoiceprintsTitle.
  ///
  /// In zh, this message translates to:
  /// **'清除声纹库'**
  String get clearVoiceprintsTitle;

  /// No description provided for @clearVoiceprintsSub.
  ///
  /// In zh, this message translates to:
  /// **'删除所有已学习的说话人声音特征和声音样本；人物档案、联系人与文字转写会完整保留。'**
  String get clearVoiceprintsSub;

  /// No description provided for @clearVoiceprintsConfirmTitle.
  ///
  /// In zh, this message translates to:
  /// **'清除全部声纹？'**
  String get clearVoiceprintsConfirmTitle;

  /// No description provided for @clearVoiceprintsConfirmBody.
  ///
  /// In zh, this message translates to:
  /// **'将立即永久删除当前账号下所有已学习的说话人声音特征和声音样本，无法撤销。人物档案、联系人姓名、历史转写与摘要均会完整保留。'**
  String get clearVoiceprintsConfirmBody;

  /// No description provided for @clearVoiceprintsAction.
  ///
  /// In zh, this message translates to:
  /// **'确认清除'**
  String get clearVoiceprintsAction;

  /// No description provided for @clearVoiceprintsDone.
  ///
  /// In zh, this message translates to:
  /// **'声纹库已清空'**
  String get clearVoiceprintsDone;

  /// No description provided for @clearVoiceprintsFailed.
  ///
  /// In zh, this message translates to:
  /// **'清除声纹失败，请稍后重试'**
  String get clearVoiceprintsFailed;

  /// No description provided for @switchToManagedAccount.
  ///
  /// In zh, this message translates to:
  /// **'切换到托管账号'**
  String get switchToManagedAccount;

  /// No description provided for @switchToSelfHosted.
  ///
  /// In zh, this message translates to:
  /// **'切换到自托管服务器'**
  String get switchToSelfHosted;

  /// No description provided for @account.
  ///
  /// In zh, this message translates to:
  /// **'账号'**
  String get account;

  /// No description provided for @modeManaged.
  ///
  /// In zh, this message translates to:
  /// **'托管账号'**
  String get modeManaged;

  /// No description provided for @modeSelfHosted.
  ///
  /// In zh, this message translates to:
  /// **'自托管服务器'**
  String get modeSelfHosted;

  /// No description provided for @connectionMode.
  ///
  /// In zh, this message translates to:
  /// **'连接方式'**
  String get connectionMode;

  /// No description provided for @signOut.
  ///
  /// In zh, this message translates to:
  /// **'退出登录'**
  String get signOut;

  /// No description provided for @signOutConfirmTitle.
  ///
  /// In zh, this message translates to:
  /// **'退出当前连接？'**
  String get signOutConfirmTitle;

  /// No description provided for @signOutConfirmBody.
  ///
  /// In zh, this message translates to:
  /// **'正在进行的录音会停止。还没上传的录音留在这台手机上，重新连接同一账号后继续上传。'**
  String get signOutConfirmBody;

  /// No description provided for @signOutFailed.
  ///
  /// In zh, this message translates to:
  /// **'没能退出，请稍后重试'**
  String get signOutFailed;

  /// No description provided for @groupGeneral.
  ///
  /// In zh, this message translates to:
  /// **'通用'**
  String get groupGeneral;

  /// No description provided for @dataUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'留存或声纹设置暂时读不到：服务器连不上，或版本较旧。'**
  String get dataUnavailable;

  /// No description provided for @settingNotSaved.
  ///
  /// In zh, this message translates to:
  /// **'没能保存，已恢复原来的设置，请重试'**
  String get settingNotSaved;

  /// No description provided for @retryLanguage.
  ///
  /// In zh, this message translates to:
  /// **'无法读取语言，点此重试'**
  String get retryLanguage;

  /// No description provided for @advanced.
  ///
  /// In zh, this message translates to:
  /// **'高级'**
  String get advanced;

  /// No description provided for @processingProgress.
  ///
  /// In zh, this message translates to:
  /// **'处理进度'**
  String get processingProgress;

  /// No description provided for @pageLanguage.
  ///
  /// In zh, this message translates to:
  /// **'网页与 AI 摘要语言'**
  String get pageLanguage;

  /// No description provided for @pageLanguageHelp.
  ///
  /// In zh, this message translates to:
  /// **'仅更改网页和 AI 摘要的语言，App 原生界面跟随系统。'**
  String get pageLanguageHelp;

  /// No description provided for @settingsSub.
  ///
  /// In zh, this message translates to:
  /// **'录音、摘要与 AI、隐私、关于'**
  String get settingsSub;

  /// No description provided for @myContent.
  ///
  /// In zh, this message translates to:
  /// **'我的内容'**
  String get myContent;

  /// No description provided for @todos.
  ///
  /// In zh, this message translates to:
  /// **'待办'**
  String get todos;

  /// No description provided for @savedAndMemory.
  ///
  /// In zh, this message translates to:
  /// **'收藏与记忆'**
  String get savedAndMemory;

  /// No description provided for @shortcutConnect.
  ///
  /// In zh, this message translates to:
  /// **'请先连接所选录音设备。未启用手机麦克风。'**
  String get shortcutConnect;

  /// No description provided for @shortcutBoard.
  ///
  /// In zh, this message translates to:
  /// **'这台设备不支持从应用停止录音，请在设备上操作。'**
  String get shortcutBoard;

  /// No description provided for @shortcutUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'暂时无法控制录音，请检查所选录音来源后重试。'**
  String get shortcutUnavailable;

  /// No description provided for @incomingPartial.
  ///
  /// In zh, this message translates to:
  /// **'部分音频未能保存，请从原应用重新分享。其余音频已保存在本机，连接服务器后可导入。'**
  String get incomingPartial;

  /// No description provided for @previousAudio.
  ///
  /// In zh, this message translates to:
  /// **'有 {count} 条待导入音频属于之前的连接'**
  String previousAudio(int count);

  /// No description provided for @transferAudio.
  ///
  /// In zh, this message translates to:
  /// **'转入当前连接'**
  String get transferAudio;

  /// No description provided for @transferConfirm.
  ///
  /// In zh, this message translates to:
  /// **'将这 {count} 条音频转入当前账号？转入后将显示文件名，不会自动上传。导入前请检查是否已上传过。'**
  String transferConfirm(int count);

  /// No description provided for @transferFailed.
  ///
  /// In zh, this message translates to:
  /// **'部分音频未能转入，请重新打开待导入列表后重试。'**
  String get transferFailed;

  /// No description provided for @shortcutForeground.
  ///
  /// In zh, this message translates to:
  /// **'请回到应用前台，再试一次开始录音。'**
  String get shortcutForeground;

  /// No description provided for @incomingFailed.
  ///
  /// In zh, this message translates to:
  /// **'有音频未能保存，请从原应用重新分享。'**
  String get incomingFailed;

  /// No description provided for @incomingSaved.
  ///
  /// In zh, this message translates to:
  /// **'分享的音频已保存在本机，连接服务器后可导入。'**
  String get incomingSaved;

  /// No description provided for @pendingAudio.
  ///
  /// In zh, this message translates to:
  /// **'待导入音频'**
  String get pendingAudio;

  /// No description provided for @audioStart.
  ///
  /// In zh, this message translates to:
  /// **'录音开始时间'**
  String get audioStart;

  /// No description provided for @importFailed.
  ///
  /// In zh, this message translates to:
  /// **'导入失败，音频仍保存在本机。请检查网络或文件格式后重试。'**
  String get importFailed;

  /// No description provided for @audioImported.
  ///
  /// In zh, this message translates to:
  /// **'已导入'**
  String get audioImported;

  /// No description provided for @importToAccount.
  ///
  /// In zh, this message translates to:
  /// **'导入当前账号'**
  String get importToAccount;

  /// No description provided for @removeCopy.
  ///
  /// In zh, this message translates to:
  /// **'移除本机副本'**
  String get removeCopy;

  /// No description provided for @removeCopyConfirm.
  ///
  /// In zh, this message translates to:
  /// **'移除本机的待导入副本？原应用中的文件会保留。'**
  String get removeCopyConfirm;

  /// No description provided for @importRecordings.
  ///
  /// In zh, this message translates to:
  /// **'导入录音'**
  String get importRecordings;

  /// No description provided for @summariesAndAi.
  ///
  /// In zh, this message translates to:
  /// **'摘要与 AI'**
  String get summariesAndAi;

  /// No description provided for @privacyAndData.
  ///
  /// In zh, this message translates to:
  /// **'隐私与数据'**
  String get privacyAndData;

  /// No description provided for @terms.
  ///
  /// In zh, this message translates to:
  /// **'热词和术语'**
  String get terms;

  /// No description provided for @termsSub.
  ///
  /// In zh, this message translates to:
  /// **'人名、公司、产品，转写和摘要照这里写'**
  String get termsSub;

  /// No description provided for @connectAi.
  ///
  /// In zh, this message translates to:
  /// **'接入 AI'**
  String get connectAi;

  /// No description provided for @connectAiSub.
  ///
  /// In zh, this message translates to:
  /// **'ChatGPT、Claude Code 等'**
  String get connectAiSub;

  /// No description provided for @phoneRecording.
  ///
  /// In zh, this message translates to:
  /// **'手机录音参数'**
  String get phoneRecording;

  /// No description provided for @phoneRecordingSub.
  ///
  /// In zh, this message translates to:
  /// **'设备名、录音分段时长'**
  String get phoneRecordingSub;

  /// No description provided for @otherDevices.
  ///
  /// In zh, this message translates to:
  /// **'其他设备与日志'**
  String get otherDevices;

  /// No description provided for @otherDevicesSub.
  ///
  /// In zh, this message translates to:
  /// **'以前用过的设备、电量和日志'**
  String get otherDevicesSub;

  /// No description provided for @termsOfService.
  ///
  /// In zh, this message translates to:
  /// **'服务条款'**
  String get termsOfService;

  /// No description provided for @openAppStore.
  ///
  /// In zh, this message translates to:
  /// **'前往 App Store'**
  String get openAppStore;

  /// No description provided for @openPlayStore.
  ///
  /// In zh, this message translates to:
  /// **'前往 Google Play'**
  String get openPlayStore;

  /// No description provided for @openFdroid.
  ///
  /// In zh, this message translates to:
  /// **'前往 F-Droid'**
  String get openFdroid;

  /// No description provided for @storeOpenFailed.
  ///
  /// In zh, this message translates to:
  /// **'打不开应用商店，请在商店里搜索 AllDayRec'**
  String get storeOpenFailed;

  /// No description provided for @versionAndLicenses.
  ///
  /// In zh, this message translates to:
  /// **'版本与开源许可'**
  String get versionAndLicenses;

  /// No description provided for @close.
  ///
  /// In zh, this message translates to:
  /// **'关闭'**
  String get close;

  /// No description provided for @helpFor.
  ///
  /// In zh, this message translates to:
  /// **'{title}说明'**
  String helpFor(Object title);

  /// No description provided for @howItRecords.
  ///
  /// In zh, this message translates to:
  /// **'录音方式'**
  String get howItRecords;

  /// No description provided for @recorderUnboundShort.
  ///
  /// In zh, this message translates to:
  /// **'绑定后开始录音，现在用的是手机麦克风'**
  String get recorderUnboundShort;

  /// No description provided for @kickedShort.
  ///
  /// In zh, this message translates to:
  /// **'配对已失效（设备可能被重置或被其他手机绑定）。重新添加即可恢复连接；若被其他手机绑定，原手机会断开。'**
  String get kickedShort;

  /// No description provided for @pauseHelp.
  ///
  /// In zh, this message translates to:
  /// **'暂停期间不录音，之后也补不回来。到时自动继续，也可以提前继续。暂停和继续都要录音设备连着手机。'**
  String get pauseHelp;

  /// No description provided for @batteryHelp.
  ///
  /// In zh, this message translates to:
  /// **'录音设备连着手机时才显示电量；有电压读数时一并显示。「充电异常」表示插着电源，但电池没在充电。'**
  String get batteryHelp;

  /// No description provided for @cardHelp.
  ///
  /// In zh, this message translates to:
  /// **'手机不在旁边时，录音先存在录音设备里，连回后自动补传。卡片上的进度条是剩余空间。'**
  String get cardHelp;

  /// No description provided for @cardSize.
  ///
  /// In zh, this message translates to:
  /// **'容量：可用 {free}，共 {total}'**
  String cardSize(Object free, Object total);

  /// No description provided for @offlineHours.
  ///
  /// In zh, this message translates to:
  /// **'约 {hours} 小时'**
  String offlineHours(Object hours);

  /// No description provided for @offlineMinutes.
  ///
  /// In zh, this message translates to:
  /// **'约 {minutes} 分钟'**
  String offlineMinutes(Object minutes);

  /// No description provided for @offlineUnder10.
  ///
  /// In zh, this message translates to:
  /// **'不足 10 分钟'**
  String get offlineUnder10;

  /// No description provided for @offlineLeft.
  ///
  /// In zh, this message translates to:
  /// **'离线可录'**
  String get offlineLeft;

  /// No description provided for @offlineHelp.
  ///
  /// In zh, this message translates to:
  /// **'离线可录{time}。这是按连续录音时实测的最高用量估算的，并向下取整；安静时用得慢，实际时长随说话多少变化。存满后会覆盖最早的录音。'**
  String offlineHelp(Object time);

  /// No description provided for @cardBusyHelp.
  ///
  /// In zh, this message translates to:
  /// **'存储卡暂不可用，请先在电脑上推出并拔掉 USB 线，稍后自动恢复；实时上传照常'**
  String get cardBusyHelp;

  /// No description provided for @cardNoneHelp.
  ///
  /// In zh, this message translates to:
  /// **'没插卡或没插好：只能实时上传，手机不在旁边时录不下来'**
  String get cardNoneHelp;

  /// No description provided for @cardErrorHelp.
  ///
  /// In zh, this message translates to:
  /// **'重插或换一张卡；实时上传照常'**
  String get cardErrorHelp;

  /// No description provided for @cardBlankHelp.
  ///
  /// In zh, this message translates to:
  /// **'卡上没有录音设备能用的 FAT32 或 exFAT 文件系统（全新的空白卡，或者 ext4、NTFS 的卡），下面可以格式化；在那之前只能实时上传'**
  String get cardBlankHelp;

  /// No description provided for @cardForeignHelp.
  ///
  /// In zh, this message translates to:
  /// **'卡上有分区或文件系统，录音设备却用不了（比如在 Mac 上抹成了 GUID 分区表，或者文件系统坏了），卡上可能还有内容。请把卡接到电脑上，先备份，再格式化成 FAT32 或 exFAT（用 MBR 分区方案，或者不分区）；在那之前只能实时上传'**
  String get cardForeignHelp;

  /// No description provided for @syncHelp.
  ///
  /// In zh, this message translates to:
  /// **'录音设备连上手机后，在后台自动取回它离线录下的音频，不耽误实时上传。补完前，服务端定稿先停在积压处，初稿和实时分析照常。'**
  String get syncHelp;

  /// No description provided for @beanSyncMore.
  ///
  /// In zh, this message translates to:
  /// **'取回录音豆录下而这台手机还没有的部分：正在录的文件边录边补，已经录完的文件在豆子停录后补传。'**
  String get beanSyncMore;

  /// No description provided for @manageHelp.
  ///
  /// In zh, this message translates to:
  /// **'「让设备响一下」会让它蜂鸣并红绿闪灯，按一下它的按键就静音。别名只存在这台手机上。'**
  String get manageHelp;

  /// No description provided for @beanWifiHelp.
  ///
  /// In zh, this message translates to:
  /// **'录音豆没在录音时可用：让它开热点，手机连上去快速取回还没有的录音，取完回到蓝牙。手机会问要不要加入它的网络；期间留在这个页面'**
  String get beanWifiHelp;

  /// No description provided for @diagnostics.
  ///
  /// In zh, this message translates to:
  /// **'设备诊断'**
  String get diagnostics;

  /// No description provided for @diagnosticsSub.
  ///
  /// In zh, this message translates to:
  /// **'实时监听，排查底噪和断流'**
  String get diagnosticsSub;

  /// No description provided for @diagnosticsHelp.
  ///
  /// In zh, this message translates to:
  /// **'录音设备的声音直接在手机上播放，不经服务器，慢约半秒。建议戴耳机，外放会被麦克风收回去。收起这一栏、离开这个页面或离开 App，都会自动关闭。'**
  String get diagnosticsHelp;

  /// No description provided for @listenColumns.
  ///
  /// In zh, this message translates to:
  /// **'每秒一行。电平、哼声（50 Hz 及谐波）：dBFS；全0：连续 10 ms 以上全是 0 的毫秒数（麦克风没数据）；满幅：削顶的样本数；丢失：蓝牙丢掉的毫秒数；延迟：从录音设备的麦克风到手机输出的毫秒数'**
  String get listenColumns;

  /// No description provided for @widgetBeanNotConnected.
  ///
  /// In zh, this message translates to:
  /// **'录音豆未连接，无法开始或停止录音（未切回手机麦克风）'**
  String get widgetBeanNotConnected;

  /// No description provided for @widgetRecorderNotConnected.
  ///
  /// In zh, this message translates to:
  /// **'录音设备未连接，请靠近设备后重试'**
  String get widgetRecorderNotConnected;

  /// No description provided for @widgetNoRecorderBound.
  ///
  /// In zh, this message translates to:
  /// **'尚未绑定录音设备，请先在「录音设备」页添加'**
  String get widgetNoRecorderBound;

  /// No description provided for @repairAvailableTitle.
  ///
  /// In zh, this message translates to:
  /// **'发现可重新配对的 {name}'**
  String repairAvailableTitle(Object name);

  /// No description provided for @repairAvailableBody.
  ///
  /// In zh, this message translates to:
  /// **'检测到这台录音设备已重置配对。点一下直接重新配对，无需进系统蓝牙设置，已有录音记录不受影响。'**
  String get repairAvailableBody;

  /// No description provided for @repairAction.
  ///
  /// In zh, this message translates to:
  /// **'一键重新配对'**
  String get repairAction;

  /// No description provided for @repairInProgress.
  ///
  /// In zh, this message translates to:
  /// **'正在发起配对…'**
  String get repairInProgress;

  /// No description provided for @errRepairNotFound.
  ///
  /// In zh, this message translates to:
  /// **'附近已找不到待重新配对的录音设备，请靠近后重试'**
  String get errRepairNotFound;

  /// No description provided for @deviceLimitReached.
  ///
  /// In zh, this message translates to:
  /// **'最多同时添加 {max} 台录音设备，请先移除一台再添加'**
  String deviceLimitReached(Object max);

  /// No description provided for @deviceLimitBanner.
  ///
  /// In zh, this message translates to:
  /// **'已添加 {count}/{max} 台录音设备（已达上限）'**
  String deviceLimitBanner(Object count, Object max);

  /// No description provided for @deviceListHeader.
  ///
  /// In zh, this message translates to:
  /// **'已添加的设备（{count}/{max}）'**
  String deviceListHeader(Object count, Object max);

  /// No description provided for @alreadyAdded.
  ///
  /// In zh, this message translates to:
  /// **'已添加'**
  String get alreadyAdded;

  /// No description provided for @deviceDisabled.
  ///
  /// In zh, this message translates to:
  /// **'已关闭'**
  String get deviceDisabled;

  /// No description provided for @deviceEnableSwitch.
  ///
  /// In zh, this message translates to:
  /// **'连接这台设备'**
  String get deviceEnableSwitch;

  /// No description provided for @beanWifiOtherBusy.
  ///
  /// In zh, this message translates to:
  /// **'另一台录音设备正在 Wi‑Fi 快传，请等它传完再试'**
  String get beanWifiOtherBusy;

  /// No description provided for @multiSourcesRecording.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个设备正在录音'**
  String multiSourcesRecording(Object count);

  /// No description provided for @activeSourcesCount.
  ///
  /// In zh, this message translates to:
  /// **'{count} 个在录'**
  String activeSourcesCount(Object count);

  /// No description provided for @phoneMicToggleSub.
  ///
  /// In zh, this message translates to:
  /// **'可与录音设备同时开启，互不影响'**
  String get phoneMicToggleSub;
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'zh'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'zh':
      return AppLocalizationsZh();
  }

  throw FlutterError(
    'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
