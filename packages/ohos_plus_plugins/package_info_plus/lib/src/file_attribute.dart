/// Stubbed Windows file attribute reader for HarmonyOS build
/// (avoids win32 5.x vs 6.x API incompatibility while keeping OHOS impl intact).
class FileAttributes {
  final String filePath;
  final DateTime? creationTime = null;
  final DateTime? lastWriteTime = null;

  FileAttributes(this.filePath);

  static ({DateTime? creationTime, DateTime? lastWriteTime})
      getFileCreationAndLastWriteTime(String filePath) {
    return (creationTime: null, lastWriteTime: null);
  }
}
