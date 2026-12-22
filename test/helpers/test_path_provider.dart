import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// CI（Linux）上没有 path_provider / shared_preferences 插件实现，而设置、
/// 数据库、插件目录都会调用它们。把应用目录指向测试自己的临时目录，
/// 避免落到 Flutter SDK 目录或降级成内存库。
void mockPlatformDirectoriesForTest(Directory dir) {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pathChannel, (call) async {
    switch (call.method) {
      case 'getApplicationSupportDirectory':
      case 'getApplicationCacheDirectory':
      case 'getTemporaryDirectory':
      case 'getExternalStorageDirectory':
      case 'getApplicationDocumentsDirectory':
        return dir.path;
      default:
        return null;
    }
  });

  const prefsChannel = MethodChannel('plugins.flutter.io/shared_preferences');
  messenger.setMockMethodCallHandler(prefsChannel, (call) async {
    if (call.method == 'getAll') return <String, Object>{};
    return true;
  });

  addTearDown(() {
    messenger.setMockMethodCallHandler(pathChannel, null);
    messenger.setMockMethodCallHandler(prefsChannel, null);
  });
}
