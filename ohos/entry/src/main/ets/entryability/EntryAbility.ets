import {
  FlutterAbility,
  FlutterEngine,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { picker, fileUri } from '@kit.CoreFileKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { OhosNativeDownloader } from './OhosNativeDownloader';
import { OhosMediaSessionManager } from './OhosMediaSessionManager';

const TAG = 'EntryAbility';
const DOWNLOAD_DIR_CHANNEL = 'i_iwara/ohos_download_dir';

export default class EntryAbility extends FlutterAbility {
  private downloadDirChannel: MethodChannel | null = null;
  private nativeDownloader: OhosNativeDownloader | null = null;
  private mediaSessionManager: OhosMediaSessionManager | null = null;
  private appMainWindow: window.Window | null = null;
  private cachedPublicDownloadDir: string | null = null;

  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine);
    GeneratedPluginRegistrant.registerWith(flutterEngine);

    const handler: MethodCallHandler = {
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        if (call.method === 'getPublicDownloadDir') {
          this.resolvePublicDownloadDir()
            .then((dirPath: string | null) => {
              result.success(dirPath);
            })
            .catch((err: Error) => {
              hilog.error(0x0000, TAG, 'getPublicDownloadDir failed: %{public}s', String(err));
              result.success(null);
            });
        } else {
          result.notImplemented();
        }
      }
    };

    this.downloadDirChannel = new MethodChannel(
      flutterEngine.dartExecutor.getBinaryMessenger(),
      DOWNLOAD_DIR_CHANNEL
    );
    this.downloadDirChannel.setMethodCallHandler(handler);
    this.nativeDownloader = new OhosNativeDownloader(
      this.context,
      flutterEngine.dartExecutor.getBinaryMessenger()
    );
    this.mediaSessionManager = new OhosMediaSessionManager(
      this.context,
      flutterEngine.dartExecutor.getBinaryMessenger()
    );
    if (this.appMainWindow) {
      this.mediaSessionManager.setMainWindow(this.appMainWindow);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    super.onWindowStageCreate(windowStage);
    windowStage.getMainWindow((err, win) => {
      if (!err && win) {
        this.appMainWindow = win;
        this.mediaSessionManager?.setMainWindow(win);
      }
    });
  }

  onForeground(): void {
    super.onForeground();
    this.mediaSessionManager?.onAppForeground();
  }

  private async resolvePublicDownloadDir(): Promise<string | null> {
    if (this.cachedPublicDownloadDir) {
      return this.cachedPublicDownloadDir;
    }
    const options = new picker.DocumentSaveOptions();
    options.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
    const documentViewPicker = new picker.DocumentViewPicker(this.context);
    const uris: Array<string> = await documentViewPicker.save(options);
    if (uris && uris.length > 0 && uris[0]) {
      const resolvedPath = new fileUri.FileUri(uris[0]).path;
      this.cachedPublicDownloadDir = resolvedPath;
      hilog.info(0x0000, TAG, 'Resolved OHOS public download dir: %{public}s', resolvedPath);
      return resolvedPath;
    }
    return null;
  }
}
