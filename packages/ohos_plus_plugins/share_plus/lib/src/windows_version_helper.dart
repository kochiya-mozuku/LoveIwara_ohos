/// Stubbed Windows version helper for HarmonyOS build
/// (avoids win32 5.x vs 6.x API incompatibility while keeping OHOS impl intact).
class VersionHelper {
  static VersionHelper instance = VersionHelper._();

  bool isWindows10RS5OrGreater = false;

  static const int kWindows10RS5BuildNumber = 17763;

  VersionHelper._();
}
