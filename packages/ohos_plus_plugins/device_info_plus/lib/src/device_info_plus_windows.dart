/// Stubbed Windows implementation of `device_info_plus` for HarmonyOS build
/// (avoids win32 5.x / win32_registry 2.x vs 6.x / 3.x incompatibility while keeping OHOS impl intact).
library;

import 'package:device_info_plus_platform_interface/device_info_plus_platform_interface.dart';

import 'model/windows_device_info.dart';

class DeviceInfoPlusWindowsPlugin extends DeviceInfoPlatform {
  static void registerWith() {
    DeviceInfoPlatform.instance = DeviceInfoPlusWindowsPlugin();
  }

  @override
  Future<BaseDeviceInfo> deviceInfo() async {
    throw UnimplementedError('Windows device_info_plus is stubbed on OHOS build.');
  }

  WindowsDeviceInfo getInfo() {
    throw UnimplementedError('Windows device_info_plus is stubbed on OHOS build.');
  }
}
