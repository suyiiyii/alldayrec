// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get tabTimeline => 'Timeline';

  @override
  String get tabLive => 'Live';

  @override
  String get tabPeople => 'People';

  @override
  String get interfaceTitle => 'Interface';

  @override
  String get appInterface => 'App interface';

  @override
  String get webInterface => 'Web interface';

  @override
  String get webUnavailable => 'Unavailable with this app or server';

  @override
  String get backToApp => 'Back to app';

  @override
  String get webLoadFailed => 'Page failed to load. Returned to the app.';

  @override
  String get webTimeout => 'Page blank or unresponsive. Returned to the app.';

  @override
  String get webOutOfScope => 'Page outside your server. Returned to the app.';

  @override
  String get tabMe => 'Me';

  @override
  String get savedNextRecording =>
      'Saved; takes effect the next time recording starts';

  @override
  String get saved => 'Saved';

  @override
  String get noMicPermission => 'No microphone permission';

  @override
  String cannotStartRecording(Object message) {
    return 'Can\'t start recording: $message';
  }

  @override
  String get refresh => 'Refresh';

  @override
  String get settings => 'Settings';

  @override
  String get recorder => 'Recorder';

  @override
  String get notSignedIn => 'Not signed in';

  @override
  String get upload => 'Upload and processing';

  @override
  String get about => 'About';

  @override
  String get catchingUp => 'Catching up';

  @override
  String get notConnected => 'Not connected';

  @override
  String get connected => 'Connected';

  @override
  String get stopping => 'Stopping';

  @override
  String get notRecording => 'Not recording';

  @override
  String statePaused(Object minutes) {
    return 'Paused · resumes in $minutes min';
  }

  @override
  String stateCatchingUp(Object time) {
    return 'Catching up · about $time left';
  }

  @override
  String get stateAway => 'Recorder out of reach';

  @override
  String stateAwaySince(Object time) {
    return 'Recorder out of reach · last seen $time';
  }

  @override
  String get statePausedAway => 'Paused · out of reach';

  @override
  String statePausedAwaySince(Object time) {
    return 'Paused · out of reach (last seen $time)';
  }

  @override
  String get awayHelp =>
      'It keeps recording to its own card and catches up once it is near the phone again';

  @override
  String get phoneMic => 'Phone microphone';

  @override
  String get backlog => 'To sync';

  @override
  String get allSynced => 'Synced';

  @override
  String aboutTime(Object time) {
    return 'about $time';
  }

  @override
  String get signal => 'Signal';

  @override
  String get signalStrong => 'Strong';

  @override
  String get signalFair => 'Fair';

  @override
  String get signalWeak => 'Weak';

  @override
  String get deviceDetails => 'Device details';

  @override
  String get starting => 'Starting';

  @override
  String piecesPending(Object count) {
    return '$count pieces to upload';
  }

  @override
  String waitingLastPieces(Object count) {
    return 'Waiting for the last $count pieces to upload';
  }

  @override
  String uploadingLeftover(Object count) {
    return 'Uploading $count leftover pieces';
  }

  @override
  String recordingError(Object error) {
    return 'Recording error: $error';
  }

  @override
  String interruptedRecovered(Object time) {
    return 'Interrupted by the system at $time, recovered';
  }

  @override
  String get stop => 'Stop';

  @override
  String get startRecording => 'Start recording';

  @override
  String get emptyNotSignedIn =>
      'Shows once you scan to sign in or enter the token';

  @override
  String get goToSettings => 'Open settings';

  @override
  String get pageLoadFailed => 'Couldn\'t load, tap to retry';

  @override
  String unbindIosForget(Object name) {
    return 'The app can\'t remove the iPhone\'s own pairing: afterwards go to Settings › Bluetooth › $name › Forget This Device. To bind it to this iPhone again, forget it first.';
  }

  @override
  String get cancel => 'Cancel';

  @override
  String get remove => 'Remove';

  @override
  String get removeRecorder => 'Remove this recorder';

  @override
  String get removeRecorderSub =>
      'This phone will stop connecting to it. Other devices and the phone microphone are unaffected';

  @override
  String removeRecorderTitle(Object name) {
    return 'Remove $name?';
  }

  @override
  String get removeRecorderBody =>
      'This phone will stop connecting to it. Other devices and the phone microphone are unaffected. Recordings on the recorder stay intact, and other phones signed in to this account are unaffected.\n\nTo re-pair it or hand it to someone else, hold the recorder button for 10 seconds until the green light breathes.';

  @override
  String get removeBeanBody =>
      'This phone will stop connecting to this bean. Other devices and the phone microphone are unaffected. Nothing on the bean or its remaining recordings will be changed.';

  @override
  String get resetPairing => 'Reset recorder Bluetooth pairing';

  @override
  String get resetPairingSub =>
      'Use only if you cannot hold the recorder button: clears paired phones on the recorder and keeps its recordings';

  @override
  String get resetPairingOffline => 'Available when the recorder is connected';

  @override
  String get connectedCatchingUp => 'Connected · catching up';

  @override
  String get syncing => 'Syncing';

  @override
  String get connecting => 'Connecting';

  @override
  String cardFreeOf(Object total) {
    return 'free of $total';
  }

  @override
  String get addRecorder => 'Add recorder';

  @override
  String get addAgain => 'Add again';

  @override
  String get notBound => 'Not bound';

  @override
  String get recorderUnboundHelp =>
      'A recorder starts recording once bound to this phone: with the phone nearby it uploads live; when the phone is away it records to its card and uploads that in the background when the phone is back, live upload carrying on. Unbound it does not record; this phone\'s microphone is used now.';

  @override
  String get kickedChip => 'Pairing lost';

  @override
  String get kickedHelp =>
      'Pairing is no longer valid and automatic reconnection has stopped. Keep the recorder nearby and add it again.';

  @override
  String kickedIosForget(Object name) {
    return ' Before adding it again, go to iPhone Settings › Bluetooth › $name › Forget This Device.';
  }

  @override
  String get recorderHelp =>
      'The recorder records whenever it is on: with the phone nearby it uploads live; when the phone is away it records to its card and uploads that in the background when the phone is back, live upload carrying on. You can pause it when needed.';

  @override
  String get pauseRecording => 'Pause recording';

  @override
  String get pauseNeedsLink => 'Connect the recorder to pause it';

  @override
  String pausedResumesIn(Object minutes) {
    return 'Paused, $minutes min left, then it resumes by itself';
  }

  @override
  String get recordingNow => 'Recording';

  @override
  String get liveListening => 'Live listening';

  @override
  String get listenOnPhone => 'Listen on this phone';

  @override
  String get listenNeedsLink => 'Connect the recorder to listen';

  @override
  String get listenHelp =>
      'Use headphones; it turns off when you fold this or leave the page';

  @override
  String get battery => 'Battery';

  @override
  String get card => 'Card';

  @override
  String get offlineSync => 'Offline recording sync';

  @override
  String get fetchingCard => 'Fetching the recordings on the card';

  @override
  String get syncLiveHelp =>
      'Catching up in the background; live upload carries on';

  @override
  String syncFirstHelp(Object left) {
    return 'Live upload starts once the current file is fetched ($left left)';
  }

  @override
  String get syncIdleHelp =>
      'Offline recordings are fetched automatically once connected';

  @override
  String get deviceManagement => 'Device';

  @override
  String get listenWaiting => 'Waiting for the recorder\'s sound and clock…';

  @override
  String get listenTime => 'Time';

  @override
  String get listenLevel => 'Level';

  @override
  String get listenHum => 'Hum';

  @override
  String get listenZeros => 'Zeros';

  @override
  String get listenClipped => 'Clip';

  @override
  String get listenLost => 'Lost';

  @override
  String get listenDelay => 'Delay';

  @override
  String listenLegend(Object queued) {
    return '$queued ms of the delay is buffered on the phone';
  }

  @override
  String get firmwareUpdate => 'Firmware update';

  @override
  String get downloadingFirmware => 'Downloading the firmware';

  @override
  String downloadFailed(Object error) {
    return 'Download failed: $error';
  }

  @override
  String get updateFirmware => 'Update firmware';

  @override
  String get unknown => 'unknown';

  @override
  String modelMatches(Object model) {
    return 'Model matches: $model';
  }

  @override
  String modelMismatch(Object model, Object firmwareModel) {
    return 'Model mismatch: the recorder is $model, the firmware is for $firmwareModel; it can\'t be updated';
  }

  @override
  String get unplugUsbFirst =>
      'Unplug the recorder\'s USB first: with USB plugged in an update hangs at erasing';

  @override
  String get keepBattery => 'Keep the battery above 30%';

  @override
  String keepBatteryNow(Object battery) {
    return 'Keep the battery above 30% (now $battery%)';
  }

  @override
  String get updateTakesMinutes =>
      'An update takes a few minutes: keep the phone next to the recorder and the app open; nothing is recorded or synced meanwhile';

  @override
  String get updateFailedHelp =>
      'If it fails midway and the recorder is gone, tapping update again can\'t reach it: connect it to a computer and recover it over USB, following the guide on our website';

  @override
  String get startUpdate => 'Start update';

  @override
  String get forceLowBatteryAction => 'Force update';

  @override
  String get forceLowBatteryTitle => 'Update despite low battery?';

  @override
  String forceLowBatteryBody(Object min, Object minVolts) {
    return 'The reported battery level or voltage is below the recommended floor ($min% / $minVolts V). If power runs out mid-update, the transfer will be interrupted. Only continue if the battery reading is wrong or you know the recorder has enough power.';
  }

  @override
  String get forceLowBatteryConfirm => 'Update anyway';

  @override
  String get dfuUsbIdleWarn =>
      'Plugged in · charging issue: power is connected, but the battery is critically low or undetected; do not touch the charging cable during the update';

  @override
  String dfuUsbIdleWarnNow(Object reading) {
    return 'Plugged in · charging issue (now $reading): power is connected, but the battery is critically low or undetected; do not touch the charging cable during the update';
  }

  @override
  String seconds(Object seconds) {
    return '$seconds s';
  }

  @override
  String minutesSeconds(Object minutes, Object seconds) {
    return '$minutes min $seconds s';
  }

  @override
  String get checking => 'Checking';

  @override
  String get updateAvailable => 'Update available';

  @override
  String get upToDate => 'Up to date';

  @override
  String get noFirmware => 'No firmware';

  @override
  String get version => 'Version';

  @override
  String get currentVersion => 'Current version';

  @override
  String get versionNotKnownYet =>
      'Not known yet: read once the recorder connects';

  @override
  String get latestVersion => 'Latest version';

  @override
  String releasedAt(Object when) {
    return 'Released $when';
  }

  @override
  String lookupFailed(Object error) {
    return 'Can\'t look it up: $error';
  }

  @override
  String get askingServer => 'Asking the server';

  @override
  String noFirmwareFor(Object model) {
    return 'The server has no firmware for $model yet';
  }

  @override
  String get lrP1UsbOnly =>
      'LR-P1 updates over USB only: connect it to a computer and follow the guide on our website (do the same to recover it if a Bluetooth update was cut off midway)';

  @override
  String get updateToLatest => 'Update to the latest version';

  @override
  String get alreadyLatest => 'Already the latest version';

  @override
  String get changelog => 'Changelog';

  @override
  String get noReleases => 'No versions released yet';

  @override
  String get tagLatest => 'Latest';

  @override
  String get tagCurrent => 'Current';

  @override
  String get noNotes => 'No notes';

  @override
  String get recentUpdates => 'Recent updates';

  @override
  String get noUpdates90Days => 'No updates in the last 90 days';

  @override
  String get succeeded => 'Succeeded';

  @override
  String get failed => 'Failed';

  @override
  String get noResult => 'No result';

  @override
  String took(Object duration) {
    return 'took $duration';
  }

  @override
  String serverNoTask(Object device) {
    return 'The server has nothing to process for $device yet';
  }

  @override
  String serverStatusFailed(Object error) {
    return 'Can\'t get the server\'s status: $error';
  }

  @override
  String hoursMinutes(Object hours, Object minutes) {
    return '$hours h $minutes min';
  }

  @override
  String minutes(Object minutes) {
    return '$minutes min';
  }

  @override
  String get recordingUploading => 'Recording, uploading as it goes';

  @override
  String get recordingUploadsPaused =>
      'Recording continues. Uploads are paused.';

  @override
  String get uploadsPausedChip => 'Uploads paused';

  @override
  String get uploading => 'Uploading';

  @override
  String get waitingToUpload => 'Waiting to upload';

  @override
  String get allUploaded => 'All uploaded';

  @override
  String get toUpload => 'To upload';

  @override
  String pieces(Object count) {
    return '$count pieces';
  }

  @override
  String get noBacklog => 'No backlog';

  @override
  String pendingSub(Object size, Object when) {
    return '$size · oldest from $when';
  }

  @override
  String get sentThisRun => 'Sent';

  @override
  String get sinceStart => 'Since the app started';

  @override
  String get uploadNow => 'Upload now';

  @override
  String get serverProcessing => 'Server processing';

  @override
  String get loading => 'Loading…';

  @override
  String get caughtUp => 'Caught up: all audio is transcribed';

  @override
  String serverBehind(Object span, Object queued) {
    return '$span of audio to process · $queued pieces queued';
  }

  @override
  String finalsHeld(Object when, Object backlog) {
    return 'Finals stop at $when while the phone uploads older audio from the card in the background$backlog; they go on once it is in, drafts and live analysis carry on';
  }

  @override
  String backlogLeft(Object size) {
    return ' ($size left)';
  }

  @override
  String backlogLeftEta(Object size, Object eta) {
    return ' ($size left, about $eta)';
  }

  @override
  String etaDone(Object span) {
    return 'Done in about $span';
  }

  @override
  String get received => 'Received';

  @override
  String get finalized => 'Finalized';

  @override
  String bindTitle(Object name) {
    return 'Bind $name?';
  }

  @override
  String get pairConfirmV2 =>
      'Check the recorder name. This recorder will be bound to your current account, and other accounts cannot connect to it. If it is later bound to another account, you will be asked to confirm before old recordings on the device are erased.';

  @override
  String get pairConfirm =>
      'Check the recorder name. This phone will pair and connect over standard Bluetooth.';

  @override
  String get beanConfirm =>
      'Check the bean name. This phone will connect directly over Bluetooth to record, without changing its vendor pairing.';

  @override
  String get sameName => 'Duplicate name. Separate the devices and scan again.';

  @override
  String get ownershipDenied =>
      'Cannot connect to this recorder. Make sure it belongs to your current account, or hold the recorder button for 10 seconds and try again.';

  @override
  String get accountUnverified =>
      'Can\'t verify your account right now. Connect to the internet and try again, or sign in again.';

  @override
  String get recorderUnreachable =>
      'Couldn\'t connect to this recorder. Make sure it is on and near your phone, then try again.';

  @override
  String get clearPending =>
      'The recorder has not confirmed clearing pairings yet. Move closer and try again.';

  @override
  String get clearConfirmed => 'Pairings cleared on the recorder';

  @override
  String get managedClear => 'Pairings cleared on the recorder';

  @override
  String get allow => 'Allow';

  @override
  String get bluetoothOff =>
      'Bluetooth is off: turn it on and recorders are looked for here';

  @override
  String get permissions => 'Permissions';

  @override
  String get permBluetooth => 'Bluetooth';

  @override
  String get permNearbyDevices => 'Nearby devices';

  @override
  String get permBluetoothWhy => 'Find and connect to the recorder';

  @override
  String get permNotifications => 'Notifications';

  @override
  String get permNotificationsWhy =>
      'A notification shows while the recorder is connected in the background';

  @override
  String get permBackground => 'Background';

  @override
  String get permBackgroundWhy =>
      'Exempt from battery optimization, so the recorder stays connected all day';

  @override
  String get permXiaomi => 'Xiaomi: lock the app';

  @override
  String get xiaomiLockHow =>
      'In recent apps, long-press AllDayRec → Lock, so cleaning up or swiping it away no longer closes it. Then turn on Autostart and set Battery saver to “No restrictions”.';

  @override
  String get xiaomiAutostart => 'Autostart';

  @override
  String get xiaomiPowerSaver => 'Battery saver';

  @override
  String get xiaomiDone => 'Done';

  @override
  String get cleanedTitle => 'Closed by the system\'s cleanup';

  @override
  String cleanedBody(Object time) {
    return 'Xiaomi\'s cleanup stopped AllDayRec at $time; nothing was recorded while it was off.';
  }

  @override
  String get gotIt => 'Got it';

  @override
  String get addRecorderHelp =>
      'Turn the recorder on (plugging in the charging cable is enough). An unbound recorder blinks blue slowly; its name is printed on it, or take the one marked “Nearest”.';

  @override
  String get searchingNearby => 'Looking for recorders nearby…';

  @override
  String get signalNear => 'Right here';

  @override
  String get signalMid => 'Nearby';

  @override
  String get signalFar => 'Farther away';

  @override
  String get signalLost => 'Weak signal, not found for now';

  @override
  String get busyOtherPhone => 'Pause reconnection on the other phone first.';

  @override
  String get boundOtherPhone => 'Previously paired';

  @override
  String get oldFirmware => 'Old firmware, state unknown';

  @override
  String get bind => 'Bind';

  @override
  String get nearest => 'Nearest';

  @override
  String get server => 'Server';

  @override
  String get serverAddress => 'Server URL';

  @override
  String get startServer => 'I don’t have a server yet';

  @override
  String get nearbyServers => 'Nearby servers';

  @override
  String get searchingServers => 'Looking for servers…';

  @override
  String get noServersFound =>
      'No servers found. Check local network access, scan a QR code or enter the address.';

  @override
  String get manualConnect => 'Connect manually';

  @override
  String get pairCheck => 'Compare these digits';

  @override
  String get pairPrompt =>
      'Compare with the computer or web page. Allow only if the digits match. Otherwise reject. Expires in two minutes.';

  @override
  String get pairRejected => 'The computer declined the request.';

  @override
  String get pairExpired => 'Request expired or already used. Try again.';

  @override
  String get pairForbidden =>
      'Pairing is disabled or restricted. Connect directly over your local network or Tailscale, without a proxy.';

  @override
  String get pairLimited => 'Too many requests. Try again later.';

  @override
  String get pairInvalid => 'Verification failed. Try again.';

  @override
  String get pairUnavailable =>
      'Couldn’t pair. Check your connection or scan the QR code.';

  @override
  String get serverFound => 'New server address verified. Resuming uploads.';

  @override
  String get startOpenFailed => 'Couldn’t open the browser.';

  @override
  String get connectServer => 'Connect to a server';

  @override
  String get connectAction => 'Connect';

  @override
  String get connectionRequired => 'Connect to a server first.';

  @override
  String get uploadsPaused => 'Uploads paused. Connect to resume.';

  @override
  String get noMicInput =>
      'No microphone input. Check mute settings or the audio source.';

  @override
  String get invalidServer => 'Enter a valid HTTP or HTTPS URL.';

  @override
  String get tokenRequired => 'Enter your access token.';

  @override
  String get hideToken => 'Hide token';

  @override
  String get showToken => 'Show token';

  @override
  String get serverHint => 'https://example.com';

  @override
  String get commandOffline =>
      'Recorder not connected. Check that it is on and nearby.';

  @override
  String get scanCode => 'Scan QR code';

  @override
  String get recorderCommand =>
      'Allow the server to change settings on this recorder?';

  @override
  String get allowCommand => 'Allow';

  @override
  String get scanToSignIn => 'Scan QR code';

  @override
  String get connectIntro =>
      'AllDayRec records your day and turns conversations into transcripts, summaries and to-dos. Your recordings are stored on your own server.';

  @override
  String get scanHint =>
      'To show the QR code, open “Connect a phone” on your server\'s web page.';

  @override
  String get noServerYet => 'No server yet?';

  @override
  String get viewDemo => 'View demo';

  @override
  String get setupGuide => 'Setup guide';

  @override
  String get demoUrl => 'https://suyiiyii.github.io/alldayrec/demo/';

  @override
  String get setupGuideUrl =>
      'https://suyiiyii.github.io/alldayrec/en/tutorial/first-run.html';

  @override
  String get deviceName => 'Device name';

  @override
  String get deviceNameHelp =>
      'The phone\'s name from the system settings. When a recorder is connected, the recorder\'s name is used instead';

  @override
  String get recordingSection => 'Recording';

  @override
  String get lockScreenTalk => 'Notifications and lock screen';

  @override
  String get lockScreenTalkHelp =>
      'Ongoing conversations and live AI summaries appear silently in notifications and on the lock screen by default. Use your phone\'s notification privacy settings to hide sensitive content on the lock screen';

  @override
  String get copiesOff => 'Off';

  @override
  String get copiesThree => '3 days';

  @override
  String get copiesThirty => '30 days';

  @override
  String get copiesForever => 'Forever';

  @override
  String get copiesExternal => 'Selected folder · Forever';

  @override
  String get copiesAfterAck =>
      'This only controls extra copies of uploaded recordings on this phone. Recordings saved on your server are not affected. Time starts when your server confirms receipt. Pending recordings stay on this phone.';

  @override
  String get copiesUpgrade =>
      'This only controls extra copies of uploaded recordings on this phone. Recordings saved on your server are not affected. Choose how long to keep the copies. With 3 or 30 days, existing copies also expire from today. Pending uploads are safe.';

  @override
  String get copiesPick => 'Choose a folder';

  @override
  String get copiesFiles =>
      'Includes iCloud Drive. Keep copies only there, without automatic cleanup.';

  @override
  String get copiesProvider =>
      'Keep copies only there, without automatic cleanup.';

  @override
  String get copiesFailed =>
      'Some uploaded recordings are stored temporarily. Retry in Settings.';

  @override
  String get copiesTemporary => 'Temporary copies';

  @override
  String get copiesConfirmRemoval =>
      'Only temporary copies on this phone will be removed. Your server already has these recordings and is not affected. Pending uploads will stay on this phone.';

  @override
  String get copiesRetryLocal =>
      'Free up space, then retry saving these copies on this phone.';

  @override
  String get copiesRetryFolder =>
      'Check folder access or choose another folder, then retry.';

  @override
  String get copiesRetryOff =>
      'Keeping copies is off. Retry to remove temporary copies from this phone. Your server already has these recordings.';

  @override
  String get copiesRemoveTitle => 'Remove temporary copies?';

  @override
  String get copiesRemove => 'Remove copies';

  @override
  String get copiesLow =>
      'Less than 1 GB free. Free up space soon to keep recording.';

  @override
  String get copiesFull =>
      'Could not save audio. Free up space and restart recording. Pending uploads are safe.';

  @override
  String get dfuUsbRequired =>
      'This recorder version must be updated over USB from a computer.';

  @override
  String get dfuBootUnknown =>
      'Can\'t read the recorder version. A Bluetooth update may get stuck. Cancel and update over USB from a computer instead.';

  @override
  String get localNetworkDenied =>
      'Allow Nearby devices in system settings to connect to a local server.';

  @override
  String get keepRecordings => 'Keep copies on this phone';

  @override
  String get keepRecordingsIos =>
      'Kept after upload in the Files app › On My iPhone › AllDayRec › recordings › date';

  @override
  String keepRecordingsAndroid(Object dir) {
    return 'Kept after upload in Android/data/$dir/files/recordings/<date>/';
  }

  @override
  String get pieceLength => 'Recording segment length';

  @override
  String piecesIos(Object foreground, Object background) {
    return 'Foreground $foreground s · background $background s';
  }

  @override
  String piecesAndroid(Object foreground, Object background, Object screenOff) {
    return 'Foreground $foreground s · background $background s · screen off $screenOff s';
  }

  @override
  String get save => 'Save';

  @override
  String get notSignInQr =>
      'Not a sign-in QR code: scan the one under “Connect phone” on the web page';

  @override
  String get pickFromAlbum => 'From album';

  @override
  String get qrCameraUnavailable =>
      'Camera unavailable. Check camera access in Settings or choose a photo.';

  @override
  String get noQrInPhoto => 'No QR code found in this image';

  @override
  String get onBattery => 'On battery';

  @override
  String get charging => 'Charging';

  @override
  String get charged => 'Charged';

  @override
  String get chargeAnomaly => 'Plugged in · charging issue';

  @override
  String caseBattery(Object percent) {
    return 'case $percent%';
  }

  @override
  String get cardFullTile => 'Full';

  @override
  String get cardFullSub => 'Offline recording stopped';

  @override
  String get cardBusyTile => 'Unavailable';

  @override
  String get cardBusySub => 'Eject it on the computer, then unplug USB';

  @override
  String get cardNoneTile => 'No card';

  @override
  String get cardNoneSub => 'Nothing is recorded while the phone is away';

  @override
  String get cardErrorTile => 'Error';

  @override
  String get cardErrorSub => 'Reseat or replace the card';

  @override
  String get cardBlankTile => 'Not formatted';

  @override
  String get cardBlankSub => 'Format it to record offline';

  @override
  String get cardForeignTile => 'Not readable';

  @override
  String get cardForeignSub => 'Back it up on a computer, then format it';

  @override
  String get cardFormattingTile => 'Formatting';

  @override
  String get formatCard => 'Format card';

  @override
  String get formatCardTitle => 'Format the card?';

  @override
  String formatCardBody(String size, String fs) {
    return 'Everything on the card will be erased and can\'t be recovered.\n\nCapacity $size, formatted as $fs; takes tens of seconds. Meanwhile recording goes to live upload only, so keep the phone near the recorder.';
  }

  @override
  String get formatCardGo => 'Erase and format';

  @override
  String get formatCardWait =>
      'Formatting, this takes tens of seconds. Keep the phone near the recorder';

  @override
  String formatCardDone(String size) {
    return 'Formatted: $size. The recorder now records to the card.';
  }

  @override
  String get formatFailHasFs =>
      'Not formatted: the card now has a file system or partition, and everything on it is still there.';

  @override
  String get formatFailChanged =>
      'Not formatted: the card in the recorder was swapped. Check its capacity and tap Format again.';

  @override
  String get formatFailNoCard =>
      'Not formatted: the recorder can\'t reach the card. Take it out, put it back firmly, and try again.';

  @override
  String get formatFailWrite =>
      'Formatting failed: the card won\'t take writes and may be broken. Try another card.';

  @override
  String get formatFailNoAnswer =>
      'The recorder didn\'t answer and may have disconnected. Once it reconnects, check the card: if it still says Not formatted, try again.';

  @override
  String get ok => 'OK';

  @override
  String advBattery(Object volts) {
    return 'Battery $volts V';
  }

  @override
  String get advCardOk => 'Card OK';

  @override
  String get advCardFull => 'Card full';

  @override
  String get advCardError => 'Card error';

  @override
  String get allowInstalls =>
      'Allow installing unknown apps in the settings that opened, then tap here again';

  @override
  String cannotOpenInstaller(Object error) {
    return 'Can\'t open the installer: $error';
  }

  @override
  String downloadFailedRetry(Object error) {
    return 'Download failed: $error; tap here to retry';
  }

  @override
  String downloadingApp(Object version, Object done, Object total) {
    return 'Downloading version $version · $done / $total MB';
  }

  @override
  String get waitingForNetwork =>
      'Waiting for the network; it carries on once connected';

  @override
  String appUpdate(Object version, Object size) {
    return 'Version $version is out$size; tap here to update';
  }

  @override
  String appUpdateSize(Object mb) {
    return ' ($mb MB)';
  }

  @override
  String get notToday => 'Not today';

  @override
  String get checkUpdate => 'Check for updates';

  @override
  String get update => 'Update';

  @override
  String updateNewer(Object version, Object size, Object mine) {
    return 'Version $version is out$size; this is $mine';
  }

  @override
  String appUpToDate(Object version) {
    return 'Up to date: $version';
  }

  @override
  String get updateUnauthorized =>
      'Your sign-in has expired. Scan the QR code to sign in again.';

  @override
  String get updateNoApk => 'The server has no Android app yet';

  @override
  String updateOffline(Object error) {
    return 'Can\'t reach the server; check the network and retry ($error)';
  }

  @override
  String updateCheckFailed(Object error) {
    return 'Check failed: $error';
  }

  @override
  String iosUpdateHow(Object version) {
    return 'This is version $version. The iPhone app updates through the App Store.';
  }

  @override
  String fdroidUpdateHow(Object version) {
    return 'This is version $version, installed from F-Droid. Updates come from F-Droid too.';
  }

  @override
  String storeUpdateHow(Object version) {
    return 'This is version $version, installed from an app store. Updates come from the store.';
  }

  @override
  String get resume => 'Resume';

  @override
  String get pause15Min => 'Pause 15 min';

  @override
  String get oneHour => '1 hour';

  @override
  String get pause1Hour => 'Pause 1 hour';

  @override
  String get linkScanning => 'Looking for the recorder';

  @override
  String linkScanningName(Object name) {
    return 'Looking for $name';
  }

  @override
  String get linkBluetoothOff => 'Bluetooth is off';

  @override
  String get linkNoPermission =>
      'No Bluetooth permission: allow it in Settings › AllDayRec';

  @override
  String get linkUnbound => 'No recorder bound';

  @override
  String get linkKicked =>
      'Pairing lost (device may have been reset or bound to another phone): add it again on the Recorder page';

  @override
  String linkElsewhere(Object name) {
    return '$name is connected to another phone';
  }

  @override
  String linkBluetoothNotOn(Object s) {
    return 'Bluetooth is not on, retrying in $s s';
  }

  @override
  String linkScanFailed(Object err, Object s) {
    return 'Scan failed ($err), retrying in $s s';
  }

  @override
  String linkConnectFailed(Object s) {
    return 'Could not connect, retrying in $s s';
  }

  @override
  String get linkAway =>
      'The recorder is away and records offline; it catches up when back';

  @override
  String linkAwaySince(Object time) {
    return 'The recorder is away and records offline (last connected $time); it catches up when back';
  }

  @override
  String get linkConnecting => 'Connecting to the recorder';

  @override
  String linkStalePairing(Object name) {
    return 'This iPhone still has an old pairing with $name: go to Settings › Bluetooth › $name › Forget This Device, then come back (retrying in 30 s)';
  }

  @override
  String get linkMtu => 'Connecting…';

  @override
  String get linkPairing => 'Pairing';

  @override
  String get linkPairingDialog => 'Pairing: tap Pair in the dialog';

  @override
  String get linkEncrypting => 'Setting up an encrypted connection';

  @override
  String get linkPairingFailed => 'Pairing did not finish, retrying in 30 s';

  @override
  String get linkServices => 'Reading the recorder\'s services';

  @override
  String get linkClock => 'Setting the recorder\'s clock';

  @override
  String get linkStatus => 'Reading the recorder\'s status';

  @override
  String get linkJoining => 'Going live';

  @override
  String get linkConnected => 'Connected · live upload';

  @override
  String get linkBeanIdle => 'Bean connected · not recording';

  @override
  String get linkBeanWifi => 'Fetching over the bean\'s Wi-Fi';

  @override
  String get beanVendorBound => 'Bound to its maker\'s app';

  @override
  String get beanVendorNotBound => 'Not bound to its maker\'s app';

  @override
  String get beanControls => 'Bean controls';

  @override
  String get beanStop => 'Stop recording';

  @override
  String get beanPauseHint =>
      'Recording resumes after a pause. Stop cancels the timer and starts syncing finished files.';

  @override
  String get beanNeedsLink => 'Connect to the bean to control recording.';

  @override
  String get beanStorageTile => 'Unreadable';

  @override
  String get beanNoStorage =>
      'The bean can\'t read its own storage, so it can\'t record now. Reconnect it, or charge it in its case for a while, then try again.';

  @override
  String get beanControlFailed =>
      'The bean did not confirm the change. Check its status and try again.';

  @override
  String get beanRecorderHelp =>
      'Use the controls here or the button on the bean. Connecting, reconnecting and finishing a Wi‑Fi transfer leave recording unchanged. Stop keeps Bluetooth connected and fetches finished recordings. A pause ends automatically unless you stop. Files are removed from the bean once the server has them in full.';

  @override
  String get beanFetching => 'Fetching the recordings on the bean';

  @override
  String get beanSyncHelp => 'Only what this phone does not have yet';

  @override
  String get beanWifi => 'Wi‑Fi fast transfer';

  @override
  String get beanWifiSub =>
      'Available once the bean stops recording; stay on this page meanwhile';

  @override
  String get beanWifiRecording =>
      'Stop recording before starting a Wi‑Fi fast transfer';

  @override
  String get beanWifiPhoneOff =>
      'The phone\'s Wi‑Fi is off: turn it on, then tap Wi‑Fi fast transfer again';

  @override
  String get beanWifiAsked =>
      'Wi‑Fi fast transfer asked for: it starts once the current transfer stops';

  @override
  String get beanWifiAskedVpn =>
      'Wi‑Fi fast transfer asked for. A VPN is on: it may fail, turn the VPN off for it';

  @override
  String get beanWifiPermission =>
      'Wi‑Fi fast transfer needs the Nearby devices permission: allow it, then tap again (if you refused it before, turn it on in the system settings)';

  @override
  String beanWifiLowBattery(Object battery) {
    return 'The last Wi‑Fi fast transfer did not start: the bean is at $battery%, below 30% it opens no hotspot; charge it past 30%, then tap again';
  }

  @override
  String get beanWifiGone =>
      'The last Wi‑Fi fast transfer did not start: the bean disconnected; tap again once it is back';

  @override
  String get beanWifiNoHotspot =>
      'The last Wi‑Fi fast transfer failed: the bean\'s hotspot did not come up; Bluetooth goes on';

  @override
  String get beanWifiNoBle =>
      'The last Wi‑Fi fast transfer stopped waiting for Bluetooth: the bean did not come back in 3 minutes. Bring it near the phone and check it is on; if another phone holds it, turn that phone\'s Bluetooth off. Once back, Bluetooth sync goes on';

  @override
  String get beanWifiDenied =>
      'The last Wi‑Fi fast transfer failed: the phone\'s question to join the bean\'s network was cancelled';

  @override
  String get beanWifiUnavailable =>
      'The last Wi‑Fi fast transfer failed: the phone\'s question to join the bean\'s network was cancelled, or it did not find the bean\'s hotspot; back on Bluetooth, tap again to retry';

  @override
  String get beanWifiBackground =>
      'The last Wi‑Fi fast transfer failed: the phone joins no hotspot for an app in the background; stay on this page meanwhile';

  @override
  String get beanWifiLeft =>
      'The app went into the background and the fast transfer ended. Sync continues when Bluetooth reconnects. Tap again for a fast transfer.';

  @override
  String get beanWifiNoJoin =>
      'The last Wi‑Fi fast transfer failed: the phone did not get onto the bean\'s hotspot in 4 tries; back on Bluetooth, tap again to retry';

  @override
  String get beanWifiJoinLate =>
      'The last Wi‑Fi fast transfer failed: Join was answered late, and 3 new hotspots from the bean went the same way; back on Bluetooth. Tap again and answer Join as soon as it is asked';

  @override
  String get beanWifiNoAsk =>
      'The last Wi‑Fi fast transfer failed: the iPhone asked nothing and did not get onto the bean\'s hotspot; back on Bluetooth. Turn Wi‑Fi off and on in Settings → Wi‑Fi, then tap again';

  @override
  String get beanWifiNoSocket =>
      'The last Wi‑Fi fast transfer failed: the phone is on the bean\'s hotspot but cannot reach the bean; turn a VPN off and try again';

  @override
  String get beanWifiNoAnswer =>
      'The last Wi‑Fi fast transfer failed: the bean did not answer the request; back on Bluetooth';

  @override
  String get beanWifiBusy =>
      'The last Wi‑Fi fast transfer failed: the bean kept saying it was busy and sent nothing; back on Bluetooth';

  @override
  String get beanWifiNoUnits =>
      'The last Wi‑Fi fast transfer failed: the bean took the request but sent no audio in 30 s; back on Bluetooth';

  @override
  String get beanWifiJoinTimeout =>
      'The last Wi‑Fi fast transfer failed: joining the bean\'s hotspot timed out. Back on Bluetooth';

  @override
  String beanWifiFailed(Object detail) {
    return 'The last Wi‑Fi fast transfer failed ($detail); back on Bluetooth';
  }

  @override
  String get wifiStepAsked =>
      'Getting the Wi‑Fi fast transfer ready; stay in the app until it joins the bean\'s Wi‑Fi…';

  @override
  String get wifiStepAndroidPrompt =>
      'Connecting to the bean’s Wi‑Fi. Stay in the app and tap Connect as soon as the system prompt appears.';

  @override
  String wifiStepAndroidReopen(Object n, Object total) {
    return 'Reopening the hotspot ($n of $total). Tap Connect as soon as the system prompt appears.';
  }

  @override
  String get wifiStepHotspot =>
      'Asking the bean to open its hotspot; stay in the app until it joins…';

  @override
  String get wifiStepJoin =>
      'Joining the bean\'s Wi‑Fi (tap Join in the system\'s question; stay in the app)…';

  @override
  String wifiStepJoinAgain(Object n) {
    return 'Joining the bean\'s Wi‑Fi; stay in the app… (try $n)';
  }

  @override
  String get wifiStepSocket => 'Connecting to the bean…';

  @override
  String wifiStepSocketAgain(Object n) {
    return 'Connecting to the bean… (try $n)';
  }

  @override
  String get wifiStepTransfer => 'Transferring';

  @override
  String get wifiStepBack => 'Reconnecting over Bluetooth…';

  @override
  String wifiStepReopen(Object n, Object total) {
    return 'Asking the bean for a new hotspot ($n of $total); answer Join right away when asked…';
  }

  @override
  String wifiStepReopened(Object n) {
    return 'hotspot reopened ($n)';
  }

  @override
  String wifiStepOf(Object n, Object total) {
    return 'Step $n of $total';
  }

  @override
  String wifiEndAll(Object audio, Object took) {
    return 'Done: $audio of recording in $took';
  }

  @override
  String wifiEndPart(Object audio, Object took) {
    return 'Stopped half way: $audio of recording in $took; Bluetooth fetches the rest';
  }

  @override
  String wifiEndReopens(Object n, Object audio, Object took) {
    return 'Hotspot reopened $n times: Wi‑Fi got $audio of recording in $took; Bluetooth fetches the rest';
  }

  @override
  String get wifiEndNone =>
      'The phone has all the recordings: no fast transfer needed';

  @override
  String get wifiEndFail =>
      'The Wi‑Fi fast transfer did not work; back on Bluetooth';

  @override
  String get beanRemoveAfterSync =>
      'Wait until the bean finishes transferring recordings';

  @override
  String linkError(Object detail) {
    return 'Recorder error: $detail';
  }

  @override
  String lastSynced(Object time, Object kb) {
    return 'Fetched $kb KB of the recorder\'s audio at $time';
  }

  @override
  String get noteRejected => 'Undecodable audio kept separately on this phone';

  @override
  String noteUploadFailed(Object detail) {
    return 'Upload failed: $detail';
  }

  @override
  String get noteUploadRefused =>
      'The server refused the upload, so uploads are paused. Unsent recordings stay on this phone. Check the server address and save to retry now.';

  @override
  String get noteUploadForbidden =>
      'This account does not have permission to upload. Uploads are paused, and unsent recordings stay on this phone.';

  @override
  String get noteUploadUnauthorized =>
      'Uploads are paused. Unsent recordings stay on this phone. Sign in to the same account to continue.';

  @override
  String get noteUploadUnauthorizedManaged =>
      'Uploads are paused. Unsent recordings stay on this phone. Sign in to the same account to continue.';

  @override
  String get reSignInAction => 'Sign in again';

  @override
  String get viewPendingAction => 'View pending';

  @override
  String get identityChangedBanner =>
      'The connected server account changed. Uploads are paused and unsent recordings stay on this phone. Please sign in again to confirm.';

  @override
  String get reSignInInvalidCredential =>
      'Sign-in could not be verified. Please scan the code again or check your connection details; unsent recordings remain on this phone.';

  @override
  String get reSignInForbidden =>
      'This account does not have permission to upload. Your current connection was not changed, and unsent recordings stay on this phone.';

  @override
  String get reSignInRetryLater =>
      'Could not verify sign-in right now. Please try again later; unsent recordings stay on this phone.';

  @override
  String noteEndFailed(Object detail) {
    return 'End signal failed: $detail';
  }

  @override
  String noteArchiveFailed(Object detail) {
    return 'Archiving failed: $detail';
  }

  @override
  String noteKilled(Object count) {
    return 'The system ended the last recording: uploading the $count pieces left; start again by hand';
  }

  @override
  String micInterrupted(Object time) {
    return 'Interrupted by the system since $time, waiting to recover';
  }

  @override
  String micRouteFailed(Object time, Object detail) {
    return 'Not recording since $time: could not resume after the input changed ($detail); retrying in the foreground';
  }

  @override
  String micResumeFailed(Object time, Object detail) {
    return 'Not recording since $time: could not resume after the interruption ($detail); retrying in the foreground';
  }

  @override
  String get dfuPreparing => 'Preparing the update';

  @override
  String get dfuRebooting => 'The recorder restarts into update mode';

  @override
  String get dfuStarting => 'Starting the update';

  @override
  String dfuProgress(Object pct, Object kbps) {
    return 'Updating $pct% · $kbps KB/s';
  }

  @override
  String get dfuDone => 'Update done, the recorder restarted';

  @override
  String get dfuAborted => 'Update cancelled';

  @override
  String dfuFailed(Object why) {
    return 'Update failed: $why (recorder still there: try again; gone: connect it to a computer and recover it over USB, following the guide on our website)';
  }

  @override
  String get dfuNoBluetooth => 'Bluetooth is unavailable';

  @override
  String get dfuUnknown => 'This iPhone does not know the recorder';

  @override
  String get dfuNoConnect => 'Cannot connect to the recorder';

  @override
  String get dfuNoService => 'The recorder has no update service';

  @override
  String get dfuNoReboot => 'The recorder did not restart';

  @override
  String dfuRefused(Object detail) {
    return 'The recorder refused update mode ($detail)';
  }

  @override
  String get dfuDropped => 'The recorder disconnected';

  @override
  String get dfuNoBootloader => 'The recorder did not enter update mode';

  @override
  String get errPermission => 'Allow Bluetooth, then tap Start again';

  @override
  String get errNotStarted => 'Start recording and connect the recorder first';

  @override
  String get errNotConnected => 'The recorder is not connected';

  @override
  String errListen(Object detail) {
    return 'Cannot play: $detail';
  }

  @override
  String get errUpdating => 'An update is under way';

  @override
  String get errLinked => 'The recorder is still connected, try again shortly';

  @override
  String get errNoModel => 'The recorder never connected: its model is unknown';

  @override
  String errModel(Object want, Object model) {
    return 'This firmware is for $want and the recorder is $model: it cannot go on';
  }

  @override
  String errSame(Object version) {
    return 'The recorder already runs $version, no update needed';
  }

  @override
  String errLowBattery(Object battery, Object min) {
    return 'Recorder battery is too low (now $battery%). Charge to at least $min% (3.65 V) or connect power before updating';
  }

  @override
  String errLowBatteryMv(Object volts, Object minVolts) {
    return 'Recorder battery voltage is too low (now $volts V). Charge to at least $minVolts V or connect power before updating';
  }

  @override
  String errLowBatteryUnknown(Object min) {
    return 'Recorder battery is too low. Charge to at least $min% (3.65 V) or connect power before updating';
  }

  @override
  String get errSha256 => 'The firmware download is incomplete, try again';

  @override
  String get errTransportMismatch =>
      'This firmware package does not match this recorder. Refresh and try again.';

  @override
  String errZip(Object detail) {
    return 'Cannot open the firmware package: $detail';
  }

  @override
  String beanBehind(Object time) {
    return '$time still only on the bean';
  }

  @override
  String get beanHeldLive => 'the live page is open; fetched once it closes';

  @override
  String get beanHeldRecording => 'fetched once the bean stops';

  @override
  String get beanStuck => 'a file cannot be read; tried again tomorrow';

  @override
  String beanEta(Object time) {
    return 'about $time to fetch';
  }

  @override
  String get consentTitle => 'Welcome to AllDayRec';

  @override
  String get consentOpenSource =>
      'A free, non-commercial open source project with no ads. Anyone can read the code.';

  @override
  String get consentNoCollection =>
      'The developer does not collect your recordings, transcripts or usage data.';

  @override
  String get setupMachine =>
      'Get a machine that runs Docker: a home computer, a NAS or a cloud server.';

  @override
  String get setupKey =>
      'Follow the guide, about 15 minutes. It uses Alibaba Cloud Bailian for transcripts and summaries, with your own API key; Alibaba Cloud charges you for it.';

  @override
  String get viewSource => 'Free and open source · View the code';

  @override
  String get consentServer =>
      'You need a server of your own. Recordings and app logs go only to the server you connect to.';

  @override
  String get consentEngines =>
      'The server may use third parties to transcribe audio and analyze text.';

  @override
  String get consentBackground =>
      'Recording continues in the background and when locked until you stop it.';

  @override
  String get consentPeople => 'Let others know before recording.';

  @override
  String get consentAgree => 'Agree and continue';

  @override
  String get privacyPolicy => 'Privacy policy';

  @override
  String get privacyPolicyUrl =>
      'https://suyiiyii.github.io/alldayrec/en/reference/app-privacy.html';

  @override
  String get micDisclosureTitle => 'Microphone access';

  @override
  String get micDisclosureBody =>
      'AllDayRec uses the microphone to record, even in the background or when locked, until you stop recording. Audio goes only to the connected server.';

  @override
  String get micDisclosureGo => 'Continue';

  @override
  String get notNow => 'Not now';

  @override
  String debugBanner(String token, int port, String until) {
    return 'Debugging · token $token · port $port · off at $until';
  }

  @override
  String get debugStop => 'Stop';

  @override
  String get debugTitle => 'Turn on the debug interface?';

  @override
  String debugBody(int hours) {
    return 'With this phone on a computer\'s USB, an agent on the computer can drive the app and the recorder: read files, turn the hotspot on and off, start and stop recording, delete files on the bean, unbind. It listens on this phone only and wants the token shown on screen; it turns off after $hours h.';
  }

  @override
  String get debugTurnOn => 'Turn on';

  @override
  String audioGenerating(Object seconds) {
    return 'Generating the audio on the server… ($seconds s elapsed)';
  }

  @override
  String audioDownloadingTotal(Object mb, Object total, Object pct) {
    return 'Downloading $mb / $total MB ($pct%)';
  }

  @override
  String audioDownloadingOnly(Object mb) {
    return 'Downloading $mb MB';
  }

  @override
  String get audioTooLong =>
      'This conversation is too long: audio can be exported for up to 3 hours';

  @override
  String get audioFailed => 'Couldn\'t export the audio, try again later';

  @override
  String get findRecorders => 'Find other nearby recorders';

  @override
  String get findNearbyRecorders => 'Find nearby recorders';

  @override
  String get findRecordersSub =>
      'List nearby devices, ring to locate, and set aliases';

  @override
  String get findRecordersHelp =>
      'Lists nearby LR recorders. Connected or unbound units can be rung to beep and flash red/green; devices bound to another account cannot be rung externally. Set aliases to tell units apart.';

  @override
  String get findBoundOther => 'Bound to another device; cannot ring';

  @override
  String get findBoundDisconnected =>
      'Not connected; connect on this phone to ring';

  @override
  String get findRing => 'Ring';

  @override
  String get findStop => 'Stop';

  @override
  String findRinging(int seconds) {
    return 'Ringing ${seconds}s';
  }

  @override
  String get findConnecting => 'Triggering…';

  @override
  String get findCurrentBound => 'Bound';

  @override
  String get findConnectedHere => 'Connected';

  @override
  String get findRecorderAction => 'Ring this recorder';

  @override
  String get findRecorderSub =>
      'Beep and flash red/green; press the button on the device to silence';

  @override
  String get aliasEdit => 'Set alias';

  @override
  String get aliasHint => 'e.g. #04 Black (leave empty to clear)';

  @override
  String get aliasClear => 'Clear';

  @override
  String get aliasSaved => 'Alias saved';

  @override
  String get errFindUnsupported =>
      'This recorder\'s firmware can\'t ring yet; update firmware first';

  @override
  String get errFindNotFound =>
      'Recorder not found nearby; move closer and try again';

  @override
  String get errFindConnectFailed =>
      'Could not connect to the recorder; it may be busy or out of range';

  @override
  String get errFindTimeout =>
      'Timed out connecting; move closer and try again';

  @override
  String get errFindWriteFailed => 'Failed to send command; try again';

  @override
  String get errFindBluetoothOff => 'Turn Bluetooth on first';

  @override
  String get beanBleSlowTitle => 'Bluetooth transfer is slow';

  @override
  String get beanBleSlowBody =>
      'Common when Apple Watch or wireless CarPlay is also connected. Try toggling Apple Watch Airplane Mode for 10 s, or use wired CarPlay.';

  @override
  String get beanBleSlowRecordingTip =>
      'Use Wi‑Fi fast transfer after stopping to catch up.';

  @override
  String get beanBleSlowWifiCta => 'Wi‑Fi fast transfer';

  @override
  String get beanBleSlowDismiss => 'Got it';

  @override
  String get retry => 'Retry';

  @override
  String get beanBleSlowReconnectCta => 'Try reconnecting';

  @override
  String beanBleSlowReconnectCooldown(int seconds) {
    return 'Reconnect (${seconds}s)';
  }

  @override
  String get beanBleSlowReconnectAsked =>
      'Bluetooth disconnected; reconnecting in ~15–25 s';

  @override
  String get beanBleSlowReconnectCooldownTip =>
      'Reconnected recently; wait about a minute before trying again';

  @override
  String get beanBleSlowReconnectBusy =>
      'Cannot reconnect during Wi‑Fi transfer or firmware update';

  @override
  String get beanBleSlowReconnectNotConnected =>
      'Bean is not connected right now';

  @override
  String get micResumingTitle => 'Resuming phone microphone recording…';

  @override
  String get micResumingBody => 'Automatically reactivating the microphone…';

  @override
  String get micInterruptedBannerTitle => 'Recording paused by interruption';

  @override
  String get micKilledBannerTitle =>
      'Previous recording was ended by the system';

  @override
  String get micKilledBody =>
      'The app was ended in the background and could not auto-resume. Tap to resume recording.';

  @override
  String get micKilledPermissionBody =>
      'Could not auto-resume after relaunch. Check microphone permission and tap to resume.';

  @override
  String get micResumeNow => 'Resume recording';

  @override
  String get audioRetentionTitle => 'Original audio retention';

  @override
  String get audioRetentionSub =>
      'Choose how long original audio stays on the server. Transcripts and summaries are unaffected.';

  @override
  String get audioRetentionForever => 'Forever';

  @override
  String audioRetentionDays(int days) {
    return '$days days';
  }

  @override
  String get audioRetentionZero => '0 days (no audio kept)';

  @override
  String get audioRetentionSaved => 'Audio retention policy updated';

  @override
  String get audioRetentionFailed => 'Could not update audio retention policy';

  @override
  String get clearVoiceprintsTitle => 'Clear voiceprints';

  @override
  String get clearVoiceprintsSub =>
      'Delete all learned speaker voiceprints and voice samples. Contacts, profiles, and transcripts stay intact.';

  @override
  String get clearVoiceprintsConfirmTitle => 'Clear all voiceprints?';

  @override
  String get clearVoiceprintsConfirmBody =>
      'This permanently deletes all learned speaker voiceprints and voice samples for this account. Contacts, profiles, transcripts, and summaries will be kept.';

  @override
  String get clearVoiceprintsAction => 'Clear voiceprints';

  @override
  String get clearVoiceprintsDone => 'Voiceprints cleared';

  @override
  String get clearVoiceprintsFailed => 'Could not clear voiceprints';

  @override
  String get switchToManagedAccount => 'Switch to a managed account';

  @override
  String get switchToSelfHosted => 'Switch to a self-hosted server';

  @override
  String get account => 'Account';

  @override
  String get modeManaged => 'Managed account';

  @override
  String get modeSelfHosted => 'Self-hosted server';

  @override
  String get connectionMode => 'Connection';

  @override
  String get signOut => 'Sign out';

  @override
  String get signOutConfirmTitle => 'Sign out of this connection?';

  @override
  String get signOutConfirmBody =>
      'Any recording in progress stops. Audio not uploaded yet stays on this phone and resumes when you reconnect the same account.';

  @override
  String get signOutFailed => 'Couldn\'t sign out. Try again later.';

  @override
  String get groupGeneral => 'General';

  @override
  String get dataUnavailable =>
      'Audio retention or voiceprint settings aren\'t available: the server can\'t be reached or is an older version.';

  @override
  String get settingNotSaved =>
      'Couldn\'t save. The setting is back as it was; try again.';

  @override
  String get retryLanguage => 'Couldn’t load language. Retry';

  @override
  String get advanced => 'Advanced';

  @override
  String get processingProgress => 'Progress';

  @override
  String get pageLanguage => 'Web and AI summary language';

  @override
  String get pageLanguageHelp =>
      'Applies to web pages and AI summaries. Native app screens follow the system language.';

  @override
  String get settingsSub => 'Recording, summaries and AI, privacy, about';

  @override
  String get myContent => 'My content';

  @override
  String get todos => 'To-dos';

  @override
  String get savedAndMemory => 'Starred and memory';

  @override
  String get shortcutConnect =>
      'Connect the selected recorder first. The phone microphone stayed off.';

  @override
  String get shortcutBoard =>
      'Use the recorder’s controls. This device does not support stopping from the app.';

  @override
  String get shortcutUnavailable =>
      'Recording control unavailable. Check the selected source and try again.';

  @override
  String get incomingPartial =>
      'Some audio could not be saved. Share those files again. Connect to import the files saved on this phone.';

  @override
  String previousAudio(int count) {
    return '$count pending from previous connections';
  }

  @override
  String get transferAudio => 'Move to this connection';

  @override
  String transferConfirm(int count) {
    return 'Move $count files to this account? Their names will become visible. Check for earlier uploads before importing. Moving files does not upload them.';
  }

  @override
  String get transferFailed =>
      'Some files could not be moved. Reopen the pending list and retry.';

  @override
  String get shortcutForeground =>
      'Return to the app and try starting the recording again.';

  @override
  String get incomingFailed =>
      'Some audio could not be saved. Share it again from the original app.';

  @override
  String get incomingSaved =>
      'Shared audio saved on this phone. Connect to a server to import it.';

  @override
  String get pendingAudio => 'Pending audio';

  @override
  String get audioStart => 'Recording start time';

  @override
  String get importFailed =>
      'Import failed. The audio is still on this phone. Check the network or file format and retry.';

  @override
  String get audioImported => 'Imported';

  @override
  String get importToAccount => 'Import into this account';

  @override
  String get removeCopy => 'Remove copy from phone';

  @override
  String get removeCopyConfirm =>
      'Remove the pending copy from this phone? The original file stays in the source app.';

  @override
  String get importRecordings => 'Import recordings';

  @override
  String get summariesAndAi => 'Summaries and AI';

  @override
  String get privacyAndData => 'Privacy and data';

  @override
  String get terms => 'Terms';

  @override
  String get termsSub =>
      'Names, companies and products, spelled right in transcripts and summaries';

  @override
  String get connectAi => 'Connect AI';

  @override
  String get connectAiSub => 'ChatGPT, Claude Code and others';

  @override
  String get phoneRecording => 'Phone recording details';

  @override
  String get phoneRecordingSub => 'Device name, recording segment length';

  @override
  String get otherDevices => 'Other devices and logs';

  @override
  String get otherDevicesSub => 'Earlier devices, their battery and logs';

  @override
  String get termsOfService => 'Terms of service';

  @override
  String get openAppStore => 'Open the App Store';

  @override
  String get openPlayStore => 'Open Google Play';

  @override
  String get openFdroid => 'Open F-Droid';

  @override
  String get storeOpenFailed =>
      'Couldn\'t open the app store. Search for AllDayRec there.';

  @override
  String get versionAndLicenses => 'Version and licenses';

  @override
  String get close => 'Close';

  @override
  String helpFor(Object title) {
    return 'About $title';
  }

  @override
  String get howItRecords => 'How it records';

  @override
  String get recorderUnboundShort =>
      'It records once bound; this phone\'s microphone is used now';

  @override
  String get kickedShort =>
      'Pairing lost (device may have been reset or bound to another phone). Add it again to reconnect; if another phone bound it, that phone is pushed out.';

  @override
  String get pauseHelp =>
      'Nothing is recorded while paused, and it can\'t be recovered later. Recording resumes by itself when the time is up, or earlier if you resume it. Pausing and resuming need the recorder connected.';

  @override
  String get batteryHelp =>
      'Shown while the recorder is connected, with the battery voltage when it reports one. \"Charging issue\" means it is plugged in but the battery is not charging.';

  @override
  String get cardHelp =>
      'While the phone is away, recordings are kept on the recorder and uploaded once it is back. The bar shows the space left.';

  @override
  String cardSize(Object free, Object total) {
    return 'Capacity: $free free of $total';
  }

  @override
  String offlineHours(Object hours) {
    return 'About $hours h';
  }

  @override
  String offlineMinutes(Object minutes) {
    return 'About $minutes min';
  }

  @override
  String get offlineUnder10 => 'Under 10 min';

  @override
  String get offlineLeft => 'of offline recording';

  @override
  String offlineHelp(Object time) {
    return '$time of offline recording. Estimated from the highest usage measured while recording nonstop, rounded down; quiet hours use less, so the actual time varies with how much is said. Once full, the oldest recordings are overwritten.';
  }

  @override
  String get cardBusyHelp =>
      'Card temporarily unavailable; eject it on the computer and unplug USB to recover; live upload carries on';

  @override
  String get cardNoneHelp =>
      'No card, or not seated: live upload only, nothing is recorded while the phone is away';

  @override
  String get cardErrorHelp =>
      'Reseat or replace the card; live upload carries on';

  @override
  String get cardBlankHelp =>
      'The card has no FAT32 or exFAT file system the recorder can use (a new blank card, or one with ext4 or NTFS); format it below. Until then, live upload only';

  @override
  String get cardForeignHelp =>
      'The card has a partition or file system the recorder can\'t use (say, erased on a Mac with a GUID partition map, or a damaged file system), and may still hold files. Put it in a computer, back it up, then format it as FAT32 or exFAT (with an MBR partition map, or none). Until then, live upload only';

  @override
  String get syncHelp =>
      'While connected, the audio the recorder recorded offline is fetched in the background without holding up live upload. Until it is in, the server\'s finals wait at the backlog; drafts and live analysis carry on.';

  @override
  String get beanSyncMore =>
      'The phone fetches what the bean recorded that it does not have yet: the file being recorded is filled in as it records, finished files after the bean stops.';

  @override
  String get manageHelp =>
      '\"Ring this recorder\" makes it beep and flash red and green; press its button to silence it. Aliases are kept on this phone only.';

  @override
  String get beanWifiHelp =>
      'While the bean is not recording: it opens a hotspot, the phone joins it to fetch what it lacks fast, then goes back to Bluetooth. The phone asks whether to join its network; stay on this page meanwhile';

  @override
  String get diagnostics => 'Device diagnostics';

  @override
  String get diagnosticsSub =>
      'Live listening, to check for noise and dropouts';

  @override
  String get diagnosticsHelp =>
      'The recorder\'s sound plays straight on the phone, not through the server, about half a second late. Use headphones: the speaker would be picked up by the microphone. It turns off when you fold this section, leave the page or leave the app.';

  @override
  String get listenColumns =>
      'A line a second. Level, hum (50 Hz and harmonics): dBFS; zeros: ms in runs of 10 ms or more of exact zeros (no data from the mic); clip: clipped samples; lost: ms lost over Bluetooth; delay: ms from the recorder\'s mic to the phone\'s output';

  @override
  String get widgetBeanNotConnected =>
      'Recorder bean is not connected; stayed on bean without switching to phone mic';

  @override
  String get widgetRecorderNotConnected =>
      'Recorder is not connected; bring it nearby and try again';

  @override
  String get widgetNoRecorderBound =>
      'No recorder is bound; add one on the Recorder page first';

  @override
  String repairAvailableTitle(Object name) {
    return 'Ready to re-pair $name';
  }

  @override
  String get repairAvailableBody =>
      'This recorder\'s pairing was reset. Tap to re-pair directly without opening Bluetooth settings; your recordings stay intact.';

  @override
  String get repairAction => 'Re-pair';

  @override
  String get repairInProgress => 'Starting pairing…';

  @override
  String get errRepairNotFound =>
      'Recorder is no longer nearby to re-pair; bring it closer and try again';

  @override
  String deviceLimitReached(Object max) {
    return 'You can add up to $max recorders. Remove one before adding another.';
  }

  @override
  String deviceLimitBanner(Object count, Object max) {
    return '$count/$max recorders added (limit reached)';
  }

  @override
  String deviceListHeader(Object count, Object max) {
    return 'Added recorders ($count/$max)';
  }

  @override
  String get alreadyAdded => 'Added';

  @override
  String get deviceDisabled => 'Off';

  @override
  String get deviceEnableSwitch => 'Connect this recorder';

  @override
  String get beanWifiOtherBusy =>
      'Another recorder is using Wi‑Fi fast transfer. Wait until it finishes and try again.';

  @override
  String multiSourcesRecording(Object count) {
    return '$count devices recording';
  }

  @override
  String activeSourcesCount(Object count) {
    return '$count recording';
  }

  @override
  String get phoneMicToggleSub => 'Can run alongside your recorders';
}
