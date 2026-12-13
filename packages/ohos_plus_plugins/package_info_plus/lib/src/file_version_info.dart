/// Stubbed Windows file version reader for HarmonyOS build
/// (avoids win32 5.x vs 6.x API incompatibility while keeping OHOS impl intact).
class FileVersionInfo {
  final String filePath;

  FileVersionInfo(this.filePath);

  void dispose() {}

  String get companyName => '';
  String get companyShortName => '';
  String get productName => '';
  String get productShortName => '';
  String get internalName => '';
  String get productVersion => '';
  String get specialBuild => '';
  String get originalFilename => '';
  String get fileDescription => '';
  String get fileVersion => '';

  String getValue(String name) => '';
}
