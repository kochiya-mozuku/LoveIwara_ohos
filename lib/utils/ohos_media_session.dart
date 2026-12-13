import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:i_iwara/utils/logger_utils.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// 纯血鸿蒙（HarmonyOS NEXT）媒体会话桥接：
/// - 播控中心（AVSession）元数据 & 播放状态同步 & 远程控制（播放/暂停/停止/拖动进度）
/// - 实况窗（灵动胶囊）与后台持续播放（`BackgroundMode.AUDIO_PLAYBACK`）
/// - 切入后台自动画中画悬浮窗（`PiPWindow`）Surface 切换
class OhosMediaSession {
  OhosMediaSession._();

  static const MethodChannel _channel = MethodChannel(
    'i_iwara/ohos_media_session',
  );
  static const String _tag = 'OhosMediaSession';

  static bool get isSupported =>
      !kIsWeb && Platform.operatingSystem == 'ohos';

  static bool _handlerInstalled = false;
  static Player? _activePlayer;
  static VideoController? _activeVideoController;
  static String? _savedOriginalWid;
  static String? _currentPipSurfaceId;
  static bool _inPip = false;
  static bool _isSwitchingPip = false;
  static bool _hasPendingPipSwitch = false;
  static bool _pendingPipActive = false;
  static String? _pendingPipSurfaceId;
  static int _pendingPipWidth = 1280;
  static int _pendingPipHeight = 720;
  static Timer? _pipStallWatchdog;
  static bool _autoPipEnabled = false;
  static int _lastWidth = 1280;
  static int _lastHeight = 720;
  static DateTime? _lastPosSync;
  static String _currentAssetId = 'loveiwara_video';
  static String _currentTitle = 'LoveIwara';
  static String _currentArtist = '';
  static String _currentCoverUrl = '';

  static final List<StreamSubscription<dynamic>> _subs = [];
  static final StreamController<double> _volumeStreamController =
      StreamController<double>.broadcast();

  /// 获取鸿蒙系统当前媒体音量（0.0 ~ 1.0）
  static Future<double> getSystemVolume() async {
    if (!isSupported) return 0.5;
    _ensureHandler();
    try {
      final result = await _channel.invokeMethod<num>('getSystemVolume');
      return (result?.toDouble() ?? 0.5).clamp(0.0, 1.0);
    } catch (e) {
      LogUtils.w('获取鸿蒙系统音量失败: $e', _tag);
      return 0.5;
    }
  }

  /// 设置鸿蒙系统媒体音量（0.0 ~ 1.0），底层经 AVVolumePanel 驱动
  static Future<void> setSystemVolume(double volume) async {
    if (!isSupported) return;
    _ensureHandler();
    try {
      await _channel.invokeMethod('setSystemVolume', {
        'volume': volume.clamp(0.0, 1.0),
      });
    } catch (e) {
      LogUtils.w('设置鸿蒙系统音量失败: $e', _tag);
    }
  }

  /// 监听鸿蒙系统实体音量键变化
  static StreamSubscription<double> listenSystemVolume(
    void Function(double) onVolume,
  ) {
    _ensureHandler();
    return _volumeStreamController.stream.listen(onVolume);
  }

  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
      final player = _activePlayer;
      if (call.method == 'onCommand' && player != null) {
        final cmd = args['command']?.toString();
        switch (cmd) {
          case 'play':
            unawaited(player.play());
            break;
          case 'pause':
            unawaited(player.pause());
            break;
          case 'stop':
            unawaited(player.pause());
            break;
          case 'seek':
            final posMs = (args['positionMs'] as num?)?.toInt();
            if (posMs != null && posMs >= 0) {
              unawaited(player.seek(Duration(milliseconds: posMs)));
            }
            break;
        }
      } else if (call.method == 'onPipSurfaceChanged' && player != null) {
        final active = args['active'] == true;
        final surfaceId = args['surfaceId']?.toString();
        final width = (args['width'] as num?)?.toInt() ?? _lastWidth;
        final height = (args['height'] as num?)?.toInt() ?? _lastHeight;
        await _handlePipSurfaceChanged(
          player: player,
          active: active,
          surfaceId: surfaceId,
          width: width,
          height: height,
        );
      } else if (call.method == 'onSystemVolumeChanged') {
        final vol = (args['volume'] as num?)?.toDouble();
        if (vol != null) {
          _volumeStreamController.add(vol.clamp(0.0, 1.0));
        }
      }
      return null;
    });
  }

  static Future<void> _handlePipSurfaceChanged({
    required Player player,
    required bool active,
    String? surfaceId,
    required int width,
    required int height,
  }) async {
    // 合并快速连续的前后台切换事件，避免短时间内多次重建 EGL 上下文导致卡死
    _pendingPipActive = active;
    _pendingPipSurfaceId = surfaceId;
    _pendingPipWidth = width;
    _pendingPipHeight = height;
    _hasPendingPipSwitch = true;

    if (_isSwitchingPip) {
      return;
    }
    _isSwitchingPip = true;
    try {
      while (_hasPendingPipSwitch) {
        _hasPendingPipSwitch = false;
        final targetActive = _pendingPipActive;
        final targetSurfaceId = _pendingPipSurfaceId;
        final targetW = _pendingPipWidth;
        final targetH = _pendingPipHeight;
        await _doPipSurfaceChanged(
          player: player,
          active: targetActive,
          surfaceId: targetSurfaceId,
          width: targetW,
          height: targetH,
        );
      }
    } finally {
      _isSwitchingPip = false;
    }
  }

  static void _armStallWatchdog(Player player) {
    _pipStallWatchdog?.cancel();
    if (!player.state.playing) return;
    final posAtSwitch = player.state.position;
    _pipStallWatchdog = Timer(const Duration(milliseconds: 650), () {
      if (!identical(_activePlayer, player)) return;
      if (!player.state.playing || player.state.buffering) return;
      // 仅在 650ms 后进度完全未推进（真正卡住）时才触发一次自愈恢复，正常切换零打扰
      if ((player.state.position - posAtSwitch).inMilliseconds.abs() < 40) {
        LogUtils.w(
          '检测到画中画切换后播放进度停滞，自动执行轻量恢复 (pos=$posAtSwitch)',
          _tag,
        );
        final platform = player.platform;
        if (platform is NativePlayer) {
          unawaited(
            platform
                .setProperty('vid', 'auto', waitForInitialization: false)
                .catchError((Object _) {}),
          );
        }
        unawaited(player.seek(posAtSwitch).catchError((Object _) {}));
      }
    });
  }

  static Future<void> _doPipSurfaceChanged({
    required Player player,
    required bool active,
    String? surfaceId,
    required int width,
    required int height,
  }) async {
    if (!identical(_activePlayer, player)) return;
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      if (active && surfaceId != null && surfaceId.isNotEmpty) {
        if (_inPip && _currentPipSurfaceId == surfaceId) {
          return;
        }
        if (!_inPip) {
          if (_savedOriginalWid == null ||
              _savedOriginalWid!.isEmpty ||
              _savedOriginalWid == '0') {
            try {
              _savedOriginalWid = await platform.getProperty('wid');
            } catch (_) {
              _savedOriginalWid = null;
            }
          }
          _inPip = true;
        }
        _currentPipSurfaceId = surfaceId;
        // 使用视频原始清晰度（上限 1920px，保持宽高比），避免小窗初始 640x360 拉伸变模糊
        int targetW = width > 0 ? width : 1280;
        int targetH = height > 0 ? height : 720;
        if (targetW > 1920 || targetH > 1920) {
          final scale = 1920.0 / (targetW > targetH ? targetW : targetH);
          targetW = (targetW * scale).round().clamp(320, 1920);
          targetH = (targetH * scale).round().clamp(320, 1920);
        }
        LogUtils.i(
          '切换到鸿蒙画中画 Surface: pipSurfaceId=$surfaceId, origWid=$_savedOriginalWid, size=${targetW}x$targetH',
          _tag,
        );
        await platform.setProperty('vo', 'null', waitForInitialization: false);
        await platform.setProperty(
          'openharmony-surface-size',
          '${targetW}x$targetH',
          waitForInitialization: false,
        );
        await platform.setProperty(
          'wid',
          surfaceId,
          waitForInitialization: false,
        );
        await platform.setProperty('vo', 'gpu', waitForInitialization: false);
        _armStallWatchdog(player);
      } else if (!active && _inPip) {
        _inPip = false;
        _currentPipSurfaceId = null;
        final origWid = _savedOriginalWid;
        LogUtils.i('退出鸿蒙画中画，恢复主 Surface: origWid=$origWid', _tag);
        if (origWid != null && origWid.isNotEmpty && origWid != '0') {
          await platform.setProperty(
            'vo',
            'null',
            waitForInitialization: false,
          );
          await platform.setProperty(
            'openharmony-surface-size',
            '${_lastWidth > 0 ? _lastWidth : 1280}x${_lastHeight > 0 ? _lastHeight : 720}',
            waitForInitialization: false,
          );
          await platform.setProperty(
            'wid',
            origWid,
            waitForInitialization: false,
          );
          await platform.setProperty('vo', 'gpu', waitForInitialization: false);
          _armStallWatchdog(player);
        }
      }
    } catch (e) {
      LogUtils.w('切换鸿蒙画中画 Surface 失败: $e', _tag);
    }
  }

  static void attachPlayer({
    required Player player,
    required VideoController videoController,
    required String assetId,
    required String title,
    required String artist,
    String? coverUrl,
    required bool autoPipEnabled,
  }) {
    if (!isSupported) return;
    _ensureHandler();
    _clearSubscriptions();

    _activePlayer = player;
    _activeVideoController = videoController;
    _autoPipEnabled = autoPipEnabled;
    _inPip = false;
    _savedOriginalWid = null;

    unawaited(
      updateMetadata(
        assetId: assetId,
        title: title,
        artist: artist,
        durationMs: player.state.duration.inMilliseconds,
        coverUrl: coverUrl,
      ),
    );
    unawaited(_pushPlaybackState(player));
    unawaited(_syncAutoPip(player));

    _subs.add(
      player.stream.playing.listen((isPlaying) {
        unawaited(_pushPlaybackState(player));
        unawaited(_syncAutoPip(player));
        if (isPlaying && !_inPip && (_savedOriginalWid == null || _savedOriginalWid == '0')) {
          final platform = player.platform;
          if (platform is NativePlayer) {
            unawaited(
              platform.getProperty('wid').then((w) {
                if (!_inPip && w.isNotEmpty && w != '0') {
                  _savedOriginalWid = w;
                }
              }).catchError((Object _) {}),
            );
          }
        }
      }),
    );
    _subs.add(
      player.stream.duration.listen((dur) {
        if (dur.inMilliseconds > 0) {
          unawaited(
            updateMetadata(
              assetId: _currentAssetId,
              title: _currentTitle,
              artist: _currentArtist,
              durationMs: dur.inMilliseconds,
              coverUrl: _currentCoverUrl,
            ),
          );
          unawaited(_pushPlaybackState(player));
        }
      }),
    );
    _subs.add(
      player.stream.rate.listen((_) {
        unawaited(_pushPlaybackState(player));
      }),
    );
    _subs.add(
      player.stream.position.listen((_) {
        final now = DateTime.now();
        if (_lastPosSync == null ||
            now.difference(_lastPosSync!).inMilliseconds >= 1500) {
          _lastPosSync = now;
          unawaited(_pushPlaybackState(player));
        }
      }),
    );
    _subs.add(
      player.stream.width.listen((w) {
        if (w != null && w > 0) {
          _lastWidth = w;
          unawaited(_syncAutoPip(player));
        }
      }),
    );
    _subs.add(
      player.stream.height.listen((h) {
        if (h != null && h > 0) {
          _lastHeight = h;
          unawaited(_syncAutoPip(player));
        }
      }),
    );
  }

  static Future<void> updateMetadata({
    required String assetId,
    required String title,
    required String artist,
    int durationMs = 0,
    String? coverUrl,
  }) async {
    if (!isSupported) return;
    _currentAssetId = assetId.isNotEmpty ? assetId : 'loveiwara_video';
    _currentTitle = title.isNotEmpty ? title : 'LoveIwara';
    _currentArtist = artist;
    _currentCoverUrl = coverUrl ?? '';
    try {
      await _channel.invokeMethod('updateMetadata', {
        'assetId': _currentAssetId,
        'title': _currentTitle,
        'artist': _currentArtist,
        'durationMs': durationMs,
        'coverUrl': _currentCoverUrl,
      });
    } catch (e) {
      LogUtils.w('更新鸿蒙播控元数据失败: $e', _tag);
    }
  }

  static Future<void> updateAutoPipEnabled(bool enabled) async {
    if (!isSupported) return;
    _autoPipEnabled = enabled;
    final player = _activePlayer;
    if (player != null) {
      await _syncAutoPip(player);
    }
  }

  static Future<void> _pushPlaybackState(Player player) async {
    if (!isSupported || !identical(_activePlayer, player)) return;
    try {
      await _channel.invokeMethod('updatePlaybackState', {
        'isPlaying': player.state.playing,
        'positionMs': player.state.position.inMilliseconds,
        'durationMs': player.state.duration.inMilliseconds,
        'speed': player.state.rate,
      });
    } catch (e) {
      LogUtils.w('同步鸿蒙播控状态失败: $e', _tag);
    }
  }

  static Future<void> _syncAutoPip(Player player) async {
    if (!isSupported || !identical(_activePlayer, player)) return;
    final shouldArm = _autoPipEnabled && player.state.playing;
    try {
      await _channel.invokeMethod('configureAutoPip', {
        'enabled': shouldArm,
        'width': _lastWidth,
        'height': _lastHeight,
      });
    } catch (e) {
      LogUtils.w('配置鸿蒙自动画中画失败: $e', _tag);
    }
  }

  static void detachPlayer(Player player) {
    if (!isSupported) return;
    if (!identical(_activePlayer, player)) return;
    _clearSubscriptions();
    _pipStallWatchdog?.cancel();
    _pipStallWatchdog = null;
    _hasPendingPipSwitch = false;
    _activePlayer = null;
    _activeVideoController = null;
    _inPip = false;
    _currentPipSurfaceId = null;
    _savedOriginalWid = null;
    unawaited(
      _channel.invokeMethod('stopSession').catchError((Object e) {
        LogUtils.w('停止鸿蒙播控会话失败: $e', _tag);
      }),
    );
  }

  static void _clearSubscriptions() {
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
  }
}
