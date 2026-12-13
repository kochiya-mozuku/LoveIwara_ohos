import {
  BinaryMessenger,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { request } from '@kit.BasicServicesKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import common from '@ohos.app.ability.common';

const TAG = 'OhosNativeDownloader';
const CHANNEL_NAME = 'i_iwara/ohos_native_download';

interface ActiveTaskEntry {
  task: request.agent.Task;
  tempPath: string;
  savePath: string;
  lastProgressEmitMs: number;
}

export class OhosNativeDownloader implements MethodCallHandler {
  private context: common.UIAbilityContext;
  private channel: MethodChannel;
  private activeTasks: Map<string, ActiveTaskEntry> = new Map();

  constructor(context: common.UIAbilityContext, messenger: BinaryMessenger) {
    this.context = context;
    this.channel = new MethodChannel(messenger, CHANNEL_NAME);
    this.channel.setMethodCallHandler(this);
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method === 'start') {
      const taskId = String(call.argument('taskId') ?? '');
      const url = String(call.argument('url') ?? '');
      const title = String(call.argument('title') ?? 'LoveIwara');
      const savePath = String(call.argument('savePath') ?? '');
      const headers = call.argument('headers') as Record<string, string> | null;
      const proxy = call.argument('proxy') as string | null;

      this.startDownload(taskId, url, title, savePath, headers, proxy)
        .then(() => result.success(true))
        .catch((err: Error) => {
          hilog.error(0x0000, TAG, 'startDownload failed: %{public}s', String(err));
          result.error('OHOS_DOWNLOAD_START_FAILED', String(err), null);
        });
    } else if (call.method === 'cancel') {
      const taskId = String(call.argument('taskId') ?? '');
      this.cancelDownload(taskId)
        .then(() => result.success(true))
        .catch((err: Error) => {
          hilog.warn(0x0000, TAG, 'cancelDownload error: %{public}s', String(err));
          result.success(false);
        });
    } else if (call.method === 'saveImagesToGallery') {
      const filePaths = (call.argument('filePaths') as Array<string> | null) ?? [];
      this.saveImagesToGallery(filePaths)
        .then((savedCount: number) => result.success(savedCount))
        .catch((err: Error) => {
          hilog.error(0x0000, TAG, 'saveImagesToGallery failed: %{public}s', String(err));
          result.success(0);
        });
    } else {
      result.notImplemented();
    }
  }

  private sanitizeId(taskId: string): string {
    return taskId.replace(/[^a-zA-Z0-9_-]/g, '_');
  }

  private ensureDir(dirPath: string): void {
    if (!dirPath) {
      return;
    }
    try {
      if (!fs.accessSync(dirPath)) {
        fs.mkdirSync(dirPath, true);
      }
    } catch (_) {
      try {
        fs.mkdirSync(dirPath, true);
      } catch (e) {
        hilog.warn(0x0000, TAG, 'mkdirSync warning for %{public}s: %{public}s', dirPath, String(e));
      }
    }
  }

  private getParentDir(filePath: string): string {
    const idx = filePath.lastIndexOf('/');
    return idx > 0 ? filePath.substring(0, idx) : '';
  }

  private removeFileQuietly(filePath: string): void {
    try {
      if (fs.accessSync(filePath)) {
        fs.unlinkSync(filePath);
      }
    } catch (_) {
      // ignore
    }
  }

  private async startDownload(
    taskId: string,
    url: string,
    title: string,
    savePath: string,
    headers: Record<string, string> | null,
    proxy: string | null,
  ): Promise<void> {
    if (!taskId || !url || !savePath) {
      throw new Error('Missing taskId, url, or savePath');
    }

    // Cancel any stale task with same taskId
    if (this.activeTasks.has(taskId)) {
      await this.cancelDownload(taskId);
    }

    const cacheSubDir = `${this.context.cacheDir}/ohos_dl`;
    this.ensureDir(cacheSubDir);

    const safeName = `${this.sanitizeId(taskId)}.part`;
    const tempPath = `${cacheSubDir}/${safeName}`;
    this.removeFileQuietly(tempPath);

    const config: request.agent.Config = {
      action: request.agent.Action.DOWNLOAD,
      url: url,
      title: title.length > 64 ? title.substring(0, 64) : title,
      description: title,
      mode: request.agent.Mode.BACKGROUND,
      overwrite: true,
      method: 'GET',
      saveas: `./ohos_dl/${safeName}`,
      network: request.agent.Network.ANY,
      gauge: true,
      retry: true,
      redirect: true,
    };

    if (headers && Object.keys(headers).length > 0) {
      config.headers = headers;
    }
    if (proxy && proxy.length > 0) {
      config.proxy = proxy;
    }

    const task = await request.agent.create(this.context, config);
    const entry: ActiveTaskEntry = {
      task: task,
      tempPath: tempPath,
      savePath: savePath,
      lastProgressEmitMs: 0,
    };
    this.activeTasks.set(taskId, entry);

    task.on('progress', (progress: request.agent.Progress) => {
      const now = Date.now();
      if (now - entry.lastProgressEmitMs < 250) {
        return;
      }
      entry.lastProgressEmitMs = now;
      const total = progress.sizes && progress.sizes.length > 0 ? progress.sizes[0] : -1;
      const payload: Record<string, Object> = {
        'taskId': taskId,
        'downloadedBytes': progress.processed,
        'totalBytes': total,
      };
      this.channel.invokeMethod('onProgress', payload);
    });

    task.on('completed', (progress: request.agent.Progress) => {
      this.activeTasks.delete(taskId);
      let finalSize = progress.processed;
      try {
        const parentDir = this.getParentDir(savePath);
        if (parentDir) {
          this.ensureDir(parentDir);
        }
        this.removeFileQuietly(savePath);
        fs.copyFileSync(tempPath, savePath);
        const stat = fs.statSync(savePath);
        finalSize = stat.size;
        this.removeFileQuietly(tempPath);
        request.agent.remove(task.tid).catch(() => {});

        const payload: Record<string, Object> = {
          'taskId': taskId,
          'finalSize': finalSize,
        };
        this.channel.invokeMethod('onCompleted', payload);
      } catch (err) {
        this.removeFileQuietly(tempPath);
        request.agent.remove(task.tid).catch(() => {});
        const payload: Record<string, Object> = {
          'taskId': taskId,
          'error': `移动下载文件失败: ${String(err)}`,
        };
        this.channel.invokeMethod('onFailed', payload);
      }
    });

    task.on('failed', (progress: request.agent.Progress) => {
      const wasActive = this.activeTasks.delete(taskId);
      this.removeFileQuietly(tempPath);
      request.agent.remove(task.tid).catch(() => {});
      if (!wasActive) {
        return;
      }
      const payload: Record<string, Object> = {
        'taskId': taskId,
        'error': `系统下载器任务失败 (state=${progress.state})`,
      };
      this.channel.invokeMethod('onFailed', payload);
    });

    await task.start();
    hilog.info(0x0000, TAG, 'Started OHOS native download task=%{public}s tid=%{public}s', taskId, task.tid);
  }

  private async cancelDownload(taskId: string): Promise<void> {
    const entry = this.activeTasks.get(taskId);
    if (!entry) {
      return;
    }
    this.activeTasks.delete(taskId);
    try {
      await entry.task.stop();
    } catch (_) {
      // ignore if already stopped
    }
    try {
      await request.agent.remove(entry.task.tid);
    } catch (_) {
      // ignore
    }
    this.removeFileQuietly(entry.tempPath);
    hilog.info(0x0000, TAG, 'Cancelled OHOS native download task=%{public}s', taskId);
  }

  private sanitizeGalleryTitle(rawTitle: string): string {
    const cleaned = rawTitle.replace(/[\\/:*?"'`<>|{}\[\]]/g, '_').trim();
    if (cleaned.length === 0) {
      return `LoveIwara_${Date.now()}`;
    }
    return cleaned.length > 180 ? cleaned.substring(0, 180) : cleaned;
  }

  private async saveImagesToGallery(filePaths: Array<string>): Promise<number> {
    const validPaths: Array<string> = [];
    const srcUris: Array<string> = [];
    const configs: Array<photoAccessHelper.PhotoCreationConfig> = [];

    for (let i = 0; i < filePaths.length; i++) {
      const fp = filePaths[i];
      if (!fp) {
        continue;
      }
      try {
        if (!fs.accessSync(fp)) {
          continue;
        }
      } catch (_) {
        continue;
      }
      const lastSlash = fp.lastIndexOf('/');
      const fileName = lastSlash >= 0 ? fp.substring(lastSlash + 1) : fp;
      const dotIdx = fileName.lastIndexOf('.');
      const rawTitle = dotIdx > 0 ? fileName.substring(0, dotIdx) : fileName;
      const ext = dotIdx > 0 && dotIdx < fileName.length - 1
        ? fileName.substring(dotIdx + 1).toLowerCase()
        : 'jpg';

      validPaths.push(fp);
      srcUris.push(fileUri.getUriFromPath(fp));
      const cfg: photoAccessHelper.PhotoCreationConfig = {
        title: this.sanitizeGalleryTitle(rawTitle),
        fileNameExtension: ext,
        photoType: photoAccessHelper.PhotoType.IMAGE,
        subtype: photoAccessHelper.PhotoSubtype.DEFAULT,
      };
      configs.push(cfg);
    }

    if (srcUris.length === 0) {
      return 0;
    }

    const helper = photoAccessHelper.getPhotoAccessHelper(this.context);
    const desUris: Array<string> = await helper.showAssetsCreationDialog(srcUris, configs);
    if (!desUris || desUris.length === 0) {
      return 0;
    }

    let saved = 0;
    const count = Math.min(validPaths.length, desUris.length);
    for (let i = 0; i < count; i++) {
      const destUri = desUris[i];
      if (!destUri) {
        continue;
      }
      let srcFile: fs.File | null = null;
      let destFile: fs.File | null = null;
      try {
        srcFile = fs.openSync(validPaths[i], fs.OpenMode.READ_ONLY);
        destFile = fs.openSync(destUri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
        fs.copyFileSync(srcFile.fd, destFile.fd);
        saved++;
      } catch (err) {
        hilog.error(0x0000, TAG, 'Copy to gallery failed for %{public}s: %{public}s', validPaths[i], String(err));
      } finally {
        if (srcFile) {
          try { fs.closeSync(srcFile); } catch (_) {}
        }
        if (destFile) {
          try { fs.closeSync(destFile); } catch (_) {}
        }
      }
    }
    hilog.info(0x0000, TAG, 'Saved %{public}d/%{public}d images to system Gallery (LoveIwara)', saved, validPaths.length);
    return saved;
  }
}
