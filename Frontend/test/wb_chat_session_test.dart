// SPDX-License-Identifier: Apache-2.0

import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, StandardMethodCodec;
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

  for (final (platform, channelName, method) in [
    (TargetPlatform.android, 'com.lalune/native', 'openWbChat'),
    (TargetPlatform.iOS, 'com.lalune/wb-chat-session', 'login'),
  ]) {
    test('imports a successful WB Chat login on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final directory = await Directory.systemTemp.createTemp(
        'lalune-wb-login-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final destination = File('${directory.path}/session.wb-session');

      final channel = MethodChannel(channelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const session =
          '{"version":1,"user_id":"account","access_token":"fixture-token","validation_key":"fixture-key"}';
      String? nativeResult = session;
      MethodCall? sent;
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent = call;
        return nativeResult;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      expect(await openWbChatLogin(destination: destination), isTrue);
      expect(sent?.method, method);
      expect(sent?.arguments, contains('laluneWbSession'));
      expect(await destination.readAsString(), session);

      nativeResult = null;
      expect(await openWbChatLogin(destination: destination), isFalse);
      expect(await destination.readAsString(), session);

      nativeResult = '{"version":1,"user_id":"account"}';
      await expectLater(
        openWbChatLogin(destination: destination),
        throwsFormatException,
      );
      expect(await destination.readAsString(), session);
    });
  }

  test('a saved session reaches the UI without manual import', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    const channel = MethodChannel('com.lalune/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'startWbChatSession' ? true : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    // Страница ВБ Чата запускается со скриптом из assets.
    await watchWbChatSession();
    expect(
      calls.map((call) => call.method),
      contains('startWbChatSession'),
    );
    expect(
      calls.last.arguments as String,
      contains('/profile/privacySettings'),
    );

    // Сохранение сообщается приложению и доходит до слушателей.
    final saved = <String>[];
    final subscription = wbChatSessionSaved.stream.listen(saved.add);
    addTearDown(subscription.cancel);
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('wbSessionSaved', 'account'),
      ),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
    expect(saved, ['account']);
  });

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
