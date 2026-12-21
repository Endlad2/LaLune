import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/utils/log_exporter.dart';

class _DestinationPicker extends FilePicker {
  _DestinationPicker(this.destination);

  final String? destination;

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
    expect(fileName, matches(r'^lalune_full_log_\d{8}_\d{6}\.txt$'));
    if (destination != null && bytes != null) {
      await File(destination!).writeAsBytes(bytes);
    }
    return destination;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('saves an SSH installation log as UTF-8 text', () async {
    final directory = await Directory.systemTemp.createTemp('lalune_log_test');
    final file = File('${directory.path}/installation.txt');
    addTearDown(() async {
      if (await file.exists()) await file.delete();
      await directory.delete();
    });
    FilePicker.platform = _DestinationPicker(file.path);
    const content = 'Установка по SSH\nПроверка SHA-256: OK';
    expect(
      await saveLogAsTxtFile(content: content, prefix: 'lalune_full_log'),
      isTrue,
    );
    expect(await file.readAsString(), content);
    FilePicker.platform = _DestinationPicker(null);
    expect(
      await saveLogAsTxtFile(content: content, prefix: 'lalune_full_log'),
      isFalse,
    );
  });
}
