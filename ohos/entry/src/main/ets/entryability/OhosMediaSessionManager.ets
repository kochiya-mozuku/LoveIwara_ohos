import {
  BinaryMessenger,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { avSession } from '@kit.AVSessionKit';
import { audio } from '@kit.AudioKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent } from '@kit.AbilityKit';
import { PiPWindow, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import common from '@ohos.app.ability.common';

const TAG = 'OhosMediaSession';
const CHANNEL_NAME = 'i_iwara/ohos_media_session';

class PipSurfaceController extends XComponentController {
  private onCreatedCb: (surfaceId: string) => void;
  private onDestroyedCb: (surfaceId: string) => void;

  constructor(
    onCreated: (surfaceId: string) => void,
    onDestroyed: (surfaceId: string) => void,
  ) {
    super();
    this.onCreatedCb = onCreated;
    this.onDestroyedCb = onDestroyed;
  }

  onSurfaceCreated(surfaceId: string): void {
    hilog.info(0x0000, TAG, 'PiP XComponent surface created: %{public}s', surfaceId);
    this.onCreatedCb(surfaceId);
  }

  onSurfaceDestroyed(surfaceId: string): void {
    hilog.info(0x0000, TAG, 'PiP XComponent surface destroyed: %{public}s', surfaceId);
    this.onDestroyedCb(surfaceId);
  }
}

export class OhosMediaSessionManager implements MethodCallHandler {
  public static sharedPipController: XComponentController = new XComponentController();
  private static hostPipSurfaceId: string = '';

  public static onHostPipXComponentLoaded(): void {
    const sid = OhosMediaSessionManager.sharedPipController.getXComponentSurfaceId();
    OhosMediaSessionManager.hostPipSurfaceId = sid;
    hilog.info(0x0000, TAG, 'Host PiP XComponent loaded, surfaceId=%{public}s', sid);
  }

  private context: common.UIAbilityContext;
  private channel: MethodChannel;
  private session: avSession.AVSession | null = null;
  private sessionInitPromise: Promise<avSession.AVSession> | null = null;
  private sessionActivated: boolean = false;
  private bgRunning: boolean = false;
  private mainWindow: window.Window | null = null;
  private pipController: PiPWindow.PiPController | null = null;
  private pipActive: boolean = false;
  private pipSessionSeq: number = 0;
  private pipStartFallbackTimer: number = -1;
  private lastSentPipSurfaceId: string = '';
  private pipWidth: number = 1280;
  private pipHeight: number = 720;
  private volumeManager: audio.AudioVolumeManager | null = null;
  private minMediaVolume: number = 0;
  private maxMediaVolume: number = 15;

  constructor(context: common.UIAbilityContext, messenger: BinaryMessenger) {
    this.context = context;
    this.channel = new MethodChannel(messenger, CHANNEL_NAME);
    this.channel.setMethodCallHandler(this);
    this.initSystemVolumeMonitor();
  }

  private initSystemVolumeMonitor(): void {
    try {
      const vm = audio.getAudioManager().getVolumeManager();
      this.volumeManager = vm;
      const minV = vm.getMinVolumeByStream(audio.StreamUsage.STREAM_USAGE_MUSIC);
      const maxV = vm.getMaxVolumeByStream(audio.StreamUsage.STREAM_USAGE_MUSIC);
      if (maxV > minV) {
        this.minMediaVolume = minV;
        this.maxMediaVolume = maxV;
      }
      vm.on('volumeChange', (event: audio.VolumeEvent) => {
        if (event.volumeType === audio.AudioVolumeType.MEDIA) {
          const span = this.maxMediaVolume - this.minMediaVolume;
          const normalized = span > 0
            ? Math.max(0, Math.min(1, (event.volume - this.minMediaVolume) / span))
            : 0;
          const payload: Record<string, Object> = { 'volume': normalized };
          this.channel.invokeMethod('onSystemVolumeChanged', payload);
        }
      });
    } catch (e) {
      hilog.warn(0x0000, TAG, 'initSystemVolumeMonitor failed: %{public}s', String(e));
    }
  }

  private getSystemVolumeNormalized(): number {
    try {
      const vm = this.volumeManager ?? audio.getAudioManager().getVolumeManager();
      this.volumeManager = vm;
      const cur = vm.getVolumeByStream(audio.StreamUsage.STREAM_USAGE_MUSIC);
      const span = this.maxMediaVolume - this.minMediaVolume;
      if (span <= 0) {
        return 0.5;
      }
      return Math.max(0, Math.min(1, (cur - this.minMediaVolume) / span));
    } catch (e) {
      hilog.warn(0x0000, TAG, 'getSystemVolume failed: %{public}s', String(e));
      return 0.5;
    }
  }

  private setSystemVolumeNormalized(volume: number): void {
    const clamped = Math.max(0, Math.min(1, volume));
    const span = this.maxMediaVolume - this.minMediaVolume;
    const rawLevel = this.minMediaVolume + clamped * span;
    // 保留两位小数，平滑触发 AVVolumePanel 更新系统媒体音量
    const targetLevel = Math.round(rawLevel * 100) / 100;
    AppStorage.setOrCreate<number>('ohos_system_volume_level', targetLevel);
  }

  public setMainWindow(win: window.Window): void {
    this.mainWindow = win;
  }

  private clearPipStartTimer(): void {
    if (this.pipStartFallbackTimer !== -1) {
      clearTimeout(this.pipStartFallbackTimer);
      this.pipStartFallbackTimer = -1;
    }
  }

  private emitPipSurface(surfaceId: string): void {
    if (!surfaceId || surfaceId === '0' || surfaceId === this.lastSentPipSurfaceId) {
      return;
    }
    this.lastSentPipSurfaceId = surfaceId;
    const targetW = this.pipWidth > 0 ? this.pipWidth : 1280;
    const targetH = this.pipHeight > 0 ? this.pipHeight : 720;
    hilog.info(
      0x0000,
      TAG,
      'Sending PiP surfaceId to Dart: %{public}s (%{public}dx%{public}d)',
      surfaceId,
      targetW,
      targetH,
    );
    const payload: Record<string, Object> = {
      'active': true,
      'surfaceId': surfaceId,
      'width': targetW,
      'height': targetH,
    };
    this.channel.invokeMethod('onPipSurfaceChanged', payload);
  }

  private tryReadAndEmitSurfaceId(attempt: number): void {
    if (!this.pipActive) {
      return;
    }
    const sid = OhosMediaSessionManager.sharedPipController.getXComponentSurfaceId() ||
      OhosMediaSessionManager.hostPipSurfaceId;
    hilog.info(0x0000, TAG, 'Poll PiP surfaceId (attempt %{public}d): %{public}s', attempt, sid);
    if (sid.length > 0 && sid !== '0') {
      this.emitPipSurface(sid);
      return;
    }
    if (attempt < 8) {
      setTimeout(() => {
        this.tryReadAndEmitSurfaceId(attempt + 1);
      }, 80);
    }
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method === 'updateMetadata') {
      const assetId = String(call.argument('assetId') ?? 'video');
      const title = String(call.argument('title') ?? 'LoveIwara');
      const artist = String(call.argument('artist') ?? '');
      const durationMs = Number(call.argument('durationMs') ?? 0);
      const coverUrl = String(call.argument('coverUrl') ?? '');
      this.updateMetadata(assetId, title, artist, durationMs, coverUrl)
        .then(() => result.success(true))
        .catch((err: Error) => {
          hilog.warn(0x0000, TAG, 'updateMetadata failed: %{public}s', String(err));
          result.success(false);
        });
    } else if (call.method === 'updatePlaybackState') {
      const isPlaying = Boolean(call.argument('isPlaying') ?? false);
      const positionMs = Number(call.argument('positionMs') ?? 0);
      const speed = Number(call.argument('speed') ?? 1.0);
      this.updatePlaybackState(isPlaying, positionMs, speed)
        .then(() => result.success(true))
        .catch((err: Error) => {
          hilog.warn(0x0000, TAG, 'updatePlaybackState failed: %{public}s', String(err));
          result.success(false);
        });
    } else if (call.method === 'configureAutoPip') {
      const enabled = Boolean(call.argument('enabled') ?? false);
      const width = Number(call.argument('width') ?? 1280);
      const height = Number(call.argument('height') ?? 720);
      this.configureAutoPip(enabled, width, height)
        .then(() => result.success(true))
        .catch((err: Error) => {
          hilog.warn(0x0000, TAG, 'configureAutoPip failed: %{public}s', String(err));
          result.success(false);
        });
    } else if (call.method === 'stopSession') {
      this.stopSession()
        .then(() => result.success(true))
        .catch((err: Error) => {
          hilog.warn(0x0000, TAG, 'stopSession failed: %{public}s', String(err));
          result.success(false);
        });
    } else if (call.method === 'getSystemVolume') {
      result.success(this.getSystemVolumeNormalized());
    } else if (call.method === 'setSystemVolume') {
      const volume = Number(call.argument('volume') ?? 0.5);
      this.setSystemVolumeNormalized(volume);
      result.success(true);
    } else {
      result.notImplemented();
    }
  }

  private async ensureSession(): Promise<avSession.AVSession> {
    if (this.session) {
      if (!this.sessionActivated) {
        await this.session.activate();
        this.sessionActivated = true;
        hilog.info(0x0000, TAG, 'AVSession re-activated');
      }
      return this.session;
    }
    if (this.sessionInitPromise) {
      return await this.sessionInitPromise;
    }
    this.sessionInitPromise = this.createAndActivateSession();
    try {
      return await this.sessionInitPromise;
    } finally {
      this.sessionInitPromise = null;
    }
  }

  private async createAndActivateSession(): Promise<avSession.AVSession> {
    // 使用 'audio' 类型：鸿蒙 NEXT 下只有 audio 会话切后台时会自动弹出实况窗胶囊，
    // 且同时支持播控中心进度条与播放/暂停/拖动控制。
    const s = await avSession.createAVSession(this.context, 'LoveIwara', 'audio');
    s.on('play', () => {
      hilog.info(0x0000, TAG, 'AVSession command received: play');
      const payload: Record<string, Object> = { 'command': 'play' };
      this.channel.invokeMethod('onCommand', payload);
    });
    s.on('pause', () => {
      hilog.info(0x0000, TAG, 'AVSession command received: pause');
      const payload: Record<string, Object> = { 'command': 'pause' };
      this.channel.invokeMethod('onCommand', payload);
    });
    s.on('stop', () => {
      hilog.info(0x0000, TAG, 'AVSession command received: stop');
      const payload: Record<string, Object> = { 'command': 'stop' };
      this.channel.invokeMethod('onCommand', payload);
    });
    s.on('seek', (timeMs: number) => {
      hilog.info(0x0000, TAG, 'AVSession command received: seek=%{public}d', timeMs);
      const payload: Record<string, Object> = {
        'command': 'seek',
        'positionMs': timeMs,
      };
      this.channel.invokeMethod('onCommand', payload);
    });
    try {
      const agent = await this.createLaunchWantAgent();
      await s.setLaunchAbility(agent);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'setLaunchAbility warning: %{public}s', String(e));
    }
    await s.activate();
    this.session = s;
    this.sessionActivated = true;
    hilog.info(0x0000, TAG, 'AVSession (audio/live-capsule) created and activated');
    return s;
  }

  private async createLaunchWantAgent(): Promise<WantAgent> {
    const info: wantAgent.WantAgentInfo = {
      wants: [
        {
          bundleName: this.context.abilityInfo.bundleName,
          abilityName: this.context.abilityInfo.name,
        },
      ],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };
    return await wantAgent.getWantAgent(info);
  }

  private async startBackgroundTask(): Promise<void> {
    if (this.bgRunning) {
      return;
    }
    try {
      const agent = await this.createLaunchWantAgent();
      await backgroundTaskManager.startBackgroundRunning(
        this.context,
        backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK,
        agent,
      );
      this.bgRunning = true;
      hilog.info(0x0000, TAG, 'Started AUDIO_PLAYBACK continuous background task');
    } catch (e) {
      hilog.warn(0x0000, TAG, 'startBackgroundRunning failed: %{public}s', String(e));
    }
  }

  private async stopBackgroundTask(): Promise<void> {
    if (!this.bgRunning) {
      return;
    }
    this.bgRunning = false;
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.context);
      hilog.info(0x0000, TAG, 'Stopped AUDIO_PLAYBACK continuous background task');
    } catch (e) {
      hilog.warn(0x0000, TAG, 'stopBackgroundRunning failed: %{public}s', String(e));
    }
  }

  private async updateMetadata(
    assetId: string,
    title: string,
    artist: string,
    durationMs: number,
    coverUrl: string,
  ): Promise<void> {
    const s = await this.ensureSession();
    const metadata: avSession.AVMetadata = {
      assetId: assetId || 'loveiwara_video',
      title: title || 'LoveIwara',
      artist: artist || 'LoveIwara',
      duration: durationMs > 0 ? Math.round(durationMs) : 0,
    };
    if (coverUrl && (coverUrl.startsWith('http://') || coverUrl.startsWith('https://'))) {
      metadata.mediaImage = coverUrl;
    }
    await s.setAVMetadata(metadata);
  }

  private async updatePlaybackState(
    isPlaying: boolean,
    positionMs: number,
    speed: number,
  ): Promise<void> {
    const s = await this.ensureSession();
    const state: avSession.AVPlaybackState = {
      state: isPlaying
        ? avSession.PlaybackState.PLAYBACK_STATE_PLAY
        : avSession.PlaybackState.PLAYBACK_STATE_PAUSE,
      speed: speed > 0 ? speed : 1.0,
      position: {
        elapsedTime: positionMs >= 0 ? Math.round(positionMs) : 0,
        updateTime: Date.now(),
      },
    };
    await s.setAVPlaybackState(state);

    if (isPlaying) {
      await this.startBackgroundTask();
    } else {
      await this.stopBackgroundTask();
    }
  }

  private async configureAutoPip(
    enabled: boolean,
    width: number,
    height: number,
  ): Promise<void> {
    if (width > 0 && height > 0) {
      this.pipWidth = Math.round(width);
      this.pipHeight = Math.round(height);
    }

    if (!PiPWindow.isPiPEnabled()) {
      hilog.warn(0x0000, TAG, 'System PiP is disabled on this device');
      return;
    }

    if (!enabled) {
      if (this.pipController) {
        try {
          this.pipController.setAutoStartEnabled(false);
        } catch (e) {
          hilog.warn(0x0000, TAG, 'disable autoStart PiP warning: %{public}s', String(e));
        }
      }
      return;
    }

    if (!this.pipController) {
      const config: PiPWindow.PiPConfiguration = {
        context: this.context,
        componentController: OhosMediaSessionManager.sharedPipController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        contentWidth: this.pipWidth,
        contentHeight: this.pipHeight,
      };
      const createdController = await PiPWindow.create(config);
      this.pipController = createdController;
      createdController.on('stateChange', (state: PiPWindow.PiPState, _reason: string) => {
        hilog.info(0x0000, TAG, 'PiP stateChange: %{public}d', state);
        if (state === PiPWindow.PiPState.ABOUT_TO_START) {
          this.pipSessionSeq += 1;
          const seq = this.pipSessionSeq;
          this.pipActive = true;
          this.lastSentPipSurfaceId = '';
          // 必须等系统完成 swapXComponent 后再让 mpv 接管 Surface，否则会与系统抢占同一 Surface 导致卡死数秒。
          // 优先等 STARTED 回调，120ms 兜底防部分自动小窗路径未派发 STARTED。
          this.clearPipStartTimer();
          this.pipStartFallbackTimer = setTimeout(() => {
            this.pipStartFallbackTimer = -1;
            if (seq === this.pipSessionSeq && this.pipActive) {
              this.tryReadAndEmitSurfaceId(0);
            }
          }, 120);
        } else if (state === PiPWindow.PiPState.STARTED) {
          this.pipActive = true;
          this.clearPipStartTimer();
          this.tryReadAndEmitSurfaceId(0);
        } else if (
          state === PiPWindow.PiPState.ABOUT_TO_STOP ||
          state === PiPWindow.PiPState.STOPPED ||
          state === PiPWindow.PiPState.ABOUT_TO_RESTORE ||
          state === PiPWindow.PiPState.ERROR
        ) {
          this.clearPipStartTimer();
          const shouldNotify = this.pipActive || this.lastSentPipSurfaceId.length > 0;
          this.lastSentPipSurfaceId = '';
          if (
            state === PiPWindow.PiPState.STOPPED ||
            state === PiPWindow.PiPState.ABOUT_TO_RESTORE ||
            state === PiPWindow.PiPState.ERROR
          ) {
            this.pipActive = false;
          }
          if (shouldNotify) {
            const payload: Record<string, Object> = { 'active': false };
            this.channel.invokeMethod('onPipSurfaceChanged', payload);
          }
        }
      });
      createdController.on('controlEvent', (control: PiPWindow.ControlEventParam) => {
        if (control.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
          const cmd = control.status === PiPWindow.PiPControlStatus.PLAY ? 'play' : 'pause';
          const payload: Record<string, Object> = { 'command': cmd };
          this.channel.invokeMethod('onCommand', payload);
        }
      });
    } else {
      try {
        this.pipController.updateContentSize(this.pipWidth, this.pipHeight);
      } catch (_) {}
    }

    const activeController = this.pipController;
    if (activeController) {
      activeController.setAutoStartEnabled(true);
    }
    hilog.info(0x0000, TAG, 'Configured OHOS auto-PiP: enabled=true (%{public}dx%{public}d)', this.pipWidth, this.pipHeight);
  }

  public onAppForeground(): void {
    if (!this.pipController || !this.pipActive) {
      return;
    }
    this.pipSessionSeq += 1;
    this.clearPipStartTimer();
    this.pipActive = false;
    this.lastSentPipSurfaceId = '';
    hilog.info(0x0000, TAG, 'App returned to foreground, stopping PiP window');
    const payload: Record<string, Object> = { 'active': false };
    this.channel.invokeMethod('onPipSurfaceChanged', payload);
    this.pipController.stopPiP().catch((err: Error) => {
      hilog.warn(0x0000, TAG, 'stopPiP on foreground warning: %{public}s', String(err));
    });
  }

  private async stopSession(): Promise<void> {
    if (this.pipController) {
      try {
        this.pipActive = false;
        this.pipController.setAutoStartEnabled(false);
        await this.pipController.stopPiP();
      } catch (_) {}
    }
    await this.stopBackgroundTask();
    if (this.session) {
      try {
        await this.session.setAVPlaybackState({
          state: avSession.PlaybackState.PLAYBACK_STATE_STOP,
        });
        await this.session.deactivate();
        this.sessionActivated = false;
      } catch (_) {}
    }
  }
}
