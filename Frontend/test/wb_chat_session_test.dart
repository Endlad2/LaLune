// SPDX-License-Identifier: Apache-2.0

import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/utils/wb_chat_session.dart';

class _SavePicker extends FilePicker {
  _SavePicker(this.path);

  final String? path;
  String? proposedName;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    proposedName = fileName;
    return path;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'opens the Android WB Chat WebView through the native channel',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      const channel = MethodChannel('com.lalune/native');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      MethodCall? sent;
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent = call;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      expect(await openWbChatLogin(), isTrue);
      expect(sent?.method, 'openWbChat');
      expect(sent?.arguments, isNull);
    },
  );

  test(
    'writes the original session only after a save location is chosen',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'lalune-wb-test-',
      );
      addTearDown(() => directory.delete(recursive: true));

      const data =
          '{"version":1,"user_id":"account","access_token":"fixture-token"}';
      final source = await File('${directory.path}/source').writeAsString(data);
      final destination = File('${directory.path}/saved.wb-session');

      FilePicker.platform = _SavePicker(null);
      expect(await exportWbChatSession(source: source), isFalse);
      expect(await destination.exists(), isFalse);

      final picker = _SavePicker(destination.path);
      FilePicker.platform = picker;
      expect(await exportWbChatSession(source: source), isTrue);
      expect(picker.proposedName, 'session.wb-session');
      expect(await destination.readAsString(), data);
      expect((await destination.stat()).mode & 0x1ff, 0x180);
    },
    skip: !(Platform.isLinux || Platform.isMacOS),
  );
}
