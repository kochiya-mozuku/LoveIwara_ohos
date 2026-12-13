
import common from '@ohos.app.ability.common';
import { AVVolumePanel } from '@kit.AudioKit';
import { FlutterPage } from '@ohos/flutter_ohos';
import { OhosMediaSessionManager } from '../entryability/OhosMediaSessionManager';

let storage = LocalStorage.getShared();
const EVENT_BACK_PRESS = 'EVENT_BACK_PRESS';

@Entry(storage)
@Component
struct Index {
  private context = getContext(this) as common.UIAbilityContext;
  @LocalStorageLink('viewId') viewId: string = "";
  @StorageLink('ohos_system_volume_level') systemVolumeLevel: number = -1;

  build() {
    Stack() {
      // 挂载一个真实 XComponent 供鸿蒙画中画（PiPWindow）swapXComponent 使用，
      // 放在 FlutterPage 下方 1x1vp 不可见，进入小窗时系统会将其 Surface 交换到悬浮窗中。
      XComponent({
        id: 'loveiwara_pip_xcomponent',
        type: XComponentType.SURFACE,
        controller: OhosMediaSessionManager.sharedPipController,
      })
        .width(1)
        .height(1)
        .backgroundColor(Color.Black)
        .onLoad(() => {
          OhosMediaSessionManager.onHostPipXComponentLoaded();
        })

      // 鸿蒙官方系统音量调节组件：position 设为 (-1, -1) 隐藏系统弹窗，由播放器自身浮层展示
      if (this.systemVolumeLevel >= 0) {
        AVVolumePanel({
          volumeLevel: this.systemVolumeLevel,
          volumeParameter: {
            position: { x: -1, y: -1 },
          },
        })
          .width(0)
          .height(0)
      }

      FlutterPage({ viewId: this.viewId })
        .width('100%')
        .height('100%')
    }
    .width('100%')
    .height('100%')
  }

  onBackPress(): boolean {
    this.context.eventHub.emit(EVENT_BACK_PRESS);
    return true;
  }
}