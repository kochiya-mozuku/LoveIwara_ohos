/// Stubbed Windows implementation of `network_info_plus` for HarmonyOS build
/// (avoids win32 5.x vs 6.x API incompatibility while keeping OHOS impl intact).
library network_info_plus_windows;

import 'package:network_info_plus_platform_interface/network_info_plus_platform_interface.dart';

class NetworkInfoPlusWindowsPlugin extends NetworkInfoPlatform {
  static void registerWith() {
    NetworkInfoPlatform.instance = NetworkInfoPlusWindowsPlugin();
  }

  @override
  Future<String?> getWifiName() async => null;

  @override
  Future<String?> getWifiBSSID() async => null;

  @override
  Future<String?> getWifiIP() async => null;

  @override
  Future<String?> getWifiIPv6() async => null;

  @override
  Future<String?> getWifiSubmask() async => null;

  @override
  Future<String?> getWifiBroadcast() async => null;

  @override
  Future<String?> getWifiGatewayIP() async => null;
}
