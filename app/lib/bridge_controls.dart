part of 'home.dart';

extension _BridgeControls on _HomeState {
  Future<Map> _bridgeState() async {
    final s = await Recorder.status();
    final name = _boundRecorderName;
    return {
      ...s,
      'source': s['source'] ?? settings?.source,
      'tag': s['tag'] ?? name,
      if (!ble && _micPause != null) 'pausedUntil': _micPauseUntil,
    };
  }

  Future<Map> _control(String method, Map args, Future<bool> Function() trusted, Future<void> Function() commit) async {
    Never fail([String code = 'invalid_params']) => throw PlatformException(code: code);
    if (args.keys.any(
      const {
        'confirm',
        'kind',
        'confirmed',
        'action_prompts',
        'card_kb',
        'kb',
        'payload_b64',
        'op',
        'frame',
        'url',
        'download_url',
        'sha256',
        'model',
        'allowLowBattery',
        'allow_low_battery',
        'skip_checks',
        'address',
        'device_id',
        'device_name',
        'server',
        'owner',
        'user_gesture',
        'session',
        'token',
      }.contains,
    )) {
      fail();
    }
    if (method.startsWith('open_')) {
      if (!await trusted() || !mounted) fail('untrusted_origin');
      switch (method) {
        case 'open_device':
          _openRecorder();
        case 'open_connection':
          _open(
            AppLocalizations.of(context).account,
            ConnectionPage(
              form: ConnectionForm(initialServer: settings!.server, onConnect: _connect),
            ),
          );
        case 'open_permissions':
          await Recorder.askPermission('settings');
      }
      return {'opened': true};
    }
    if (method == 'retry_upload') {
      await commit();
      await Recorder.retryUpload();
      return {'accepted': true};
    }
    final s = await _bridgeState();
    final summary = recorderSummary(s), source = args['source'];
    final device = summary['device_name'];
    final generation = _sessionGen;
    bool current() => mounted && generation == _sessionGen && _signedIn;
    if (stopping || Recorder.hold || s['dfuBusy'] == true) fail('busy');
    if (method != 'device_action' && args.containsKey('device')) fail();
    if (method == 'set_recording_source') {
      if (!const {'phone', 'ble', 'bean'}.contains(source)) fail();
      if (source != 'phone') {
        final name = (await Recorder.recorder())['name'];
        if (name is! String || !name.startsWith(source == 'bean' ? 'D3200-' : 'LR-')) {
          fail('device_not_connected');
        }
      }
      await commit();
      await _setSource(source == 'phone' ? 'mic' : 'ble');
      return recorderSummary(await _bridgeState());
    }

    final link = s['link'];
    if (source != 'phone' && link is Map &&
        (link['code'] == 'permission_denied' || link['detail'] == 'permission_denied')) {
      fail('permission_denied');
    }
    final recording = method == 'recording_control';
    final action = args['action'];
    final seconds = args['seconds'];
    if (action is! String) fail();
    if (recording) {
      if (!const ['start', 'pause', 'resume', 'stop'].contains(action) ||
          !const ['phone', 'ble', 'bean'].contains(source)) {
        fail();
      }
      if (source == 'bean' && (summary['connected'] != true || device == null)) fail('device_not_connected');
      final bothActive = s['source'] == 'both';
      if (!bothActive && (source != summary['source'] || (source == 'phone') == ble)) {
        fail('device_not_supported');
      }
      if (args.containsKey('seconds') && (action != 'pause' || seconds is! int || seconds < 1 || seconds > 86400)) {
        fail();
      }
      if (source == 'phone') {
        final hasDevices = boundDeviceList(s).isNotEmpty;
        final micRunning = hasDevices ? micStatusMap(s)['running'] == true : s['running'] == true;
        if (action == 'pause' && !micRunning) fail('busy');
        await commit();
        if (action == 'pause' || action == 'stop') {
          if (hasDevices) {
            await _stopMic();
          } else {
            await _stop();
          }
          final after = await Recorder.status();
          final stillRunning = hasDevices ? micStatusMap(after)['running'] == true : after['running'] == true;
          if (!current() || stillRunning) {
            fail('busy');
          }
          if (action == 'pause' && await trusted()) {
            final duration = Duration(seconds: seconds ?? _pauseSeconds);
            _micPauseUntil = DateTime.now().add(duration).millisecondsSinceEpoch;
            _micPause = Timer(duration, () {
              _micPause = null;
              if (current() && !_micRunning) {
                if (hasDevices) {
                  _startMic(checkPermission: false).ignore();
                } else if (!ble && !running) {
                  _start(checkPermission: false).ignore();
                }
              }
            });
          }
        } else if (!micRunning) {
          final error = hasDevices
              ? await _startMic(shortcut: true, trusted: trusted)
              : await _start(shortcut: true, trusted: trusted);
          if (error != null) fail('permission_denied');
          // Android starts a foreground service asynchronously.
          for (var tries = 0; tries < 30 && current(); tries++) {
            final after = await Recorder.status();
            if (hasDevices ? micStatusMap(after)['running'] == true : after['running'] == true) break;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
        return recorderSummary(await _bridgeState());
      }
      if (source == 'bean') {
        if (device != args['_clicked'] || device != (await Recorder.recorder())['name']) {
          fail('user_gesture_required');
        }
        await commit();
        await Recorder.beanControl(action, action == 'pause' ? seconds ?? _pauseSeconds : 0);
        return recorderSummary(await _bridgeState());
      }
      if (action != 'pause' && action != 'resume') fail('device_not_supported');
    }
    if (summary['device_type'] != 'lr') fail('device_not_supported');
    if (device is! String ||
        !RegExp(r'^LR-[A-Z0-9]+(?:-[A-Z0-9]+)*-[0-9A-F]{4}$').hasMatch(device) ||
        (args.containsKey('device') && args['device'] != device)) {
      fail('device_not_connected');
    }
    final op = recording ? 'pause' : action;
    if (!boardActions.contains(op)) fail();
    final file = args['file_id'], gain = args['gain_db'], version = args['version'];
    final force = args.containsKey('force') ? args['force'] : false;
    if (force is! bool || (args.containsKey('force') && op != 'format')) fail();
    if (op == 'delete' || op == 'reread_file') {
      if (file is! int || file < 0 || file > 0xffffffff) fail();
    } else if (args.containsKey('file_id')) {
      fail();
    }
    if (op == 'gain' && (gain is! num || gain < -20 || gain > 20 || (gain * 2) % 1 != 0)) {
      fail();
    }
    if (args.containsKey('seconds') &&
        (seconds is! int ||
            seconds < 0 ||
            !const ['pause', 'find'].contains(op) ||
            seconds > (op == 'find' ? 60 : 86400))) {
      fail();
    }
    final hw = s['hw'] as Map;
    Map? firmware;
    String? deviceTransport;
    if (op == 'firmware_update') {
      if (version is! String || version.trim().isEmpty) fail();
      checkBridgeDfu(hw);
      final rec = await Recorder.recorder();
      deviceTransport = deviceOtaTransport(rec);
      if (Platform.isAndroid && deviceTransport != otaTransportMcumgr && rec['bootloader'] == '0.6.0') {
        fail('device_not_supported');
      }
      firmware = await boardFirmware(hw['model'], version, settings!, transport: deviceTransport);
    }
    if (!await trusted() || !mounted) fail('untrusted_origin');
    final duration = action == 'resume' ? 0 : seconds ?? (op == 'find' ? 30 : null);
    final facts = await prepareBoardAction(
      context,
      device,
      op,
      trusted,
      account: settings,
      file: file,
      force: force,
      firmwareModel: firmware?['model'],
      detail: switch (op) {
        'gain' => '$gain dB',
        'firmware_update' => '$version',
        'pause' || 'find' when duration != null => '$duration s',
        _ => '',
      },
    );
    await commit();
    if (!mounted) fail('cancelled');
    final l = AppLocalizations.of(context);
    Future<void> perform() async {
      if (op == 'unbind') {
        await Recorder.unbind(device: device, session: facts['session']);
        if (current()) await _setSource('mic');
        if (current()) await releaseHold(device);
      } else if (firmware != null) {
        await installFirmware(
          firmware,
          hw['battery'],
          hw['mv'],
          hw['charge'],
          deviceTransport: deviceTransport,
          account: settings!,
          current: () async => current() && (await Recorder.recorder())['name'] == device && await trusted(),
        );
      } else {
        final answer = await Recorder.boardAction(device, op, {
          ...facts,
          'value': op == 'gain' ? (40 + gain * 2).toInt() : duration ?? facts['defaultPause'],
        });
        if (op == 'format') {
          final err = answer['status'] as int;
          if (err == -17 && force) fail('firmware_upgrade_required');
          if (err != 0) {
            throw PlatformException(code: 'io_error', message: formatFailText(l, err));
          }
          if (current()) _showSnack(l.formatCardDone(sizeText(facts['kb'])));
        }
      }
    }

    if (op == 'format' || firmware != null) {
      if (op == 'format') _showSnack(l.formatCardWait);
      unawaited(
        perform().catchError((Object e) {
          final code = e is PlatformException ? e.code : 'io_error';
          Recorder.commandLog({
            'command_id': args['command_id'],
            'action': op,
            'outcome': code == 'timeout' ? 'timeout' : 'error',
            'error': code,
          }).ignore();
          if (current()) {
            _showSnack(
              code == 'firmware_upgrade_required'
                  ? upgradeRequired(l)
                  : e is PlatformException && e.message != null
                  ? e.message!
                  : op == 'format'
                  ? l.formatFailNoAnswer
                  : l.downloadFailed(code),
            );
          }
        }),
      );
    } else {
      await perform();
    }
    return recording ? recorderSummary(await _bridgeState()) : {'command_id': args['command_id'], 'accepted': true};
  }
}
