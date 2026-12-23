// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/mrtt_max_turn.dart';
import 'toast.dart';
import 'point_dialog.dart';
import 'glass_dialog.dart';

final _groupUrl = RegExp(r'^https://web\.max\.ru/-[0-9]+$');

/// Единственный экземпляр привязки: его же открывает POST /tots/max/binding.
final maxBinding = MaxBinding();

/// MAX binding: the account and the group that will carry the tunnel call.
///
/// The session is created once and then reused: `tots-client --max_connect`
/// opens the bound group in the persistent browser profile (desktop) or the
/// saved cookies (phone), so changing the binding does not require a new login.
class MaxBinding extends ChangeNotifier {
  String? groupUrl;
  bool busy = false;
  bool _loaded = false;

  bool get bound => groupUrl != null;

  /// Where the ToTS core and the LaLune backends look for the binding.
  static Future<File> bindingFile() async {
    final String directory;
    if (Platform.isAndroid) {
      directory = '${(await getApplicationSupportDirectory()).path}/la-lune';
    } else if (Platform.isIOS) {
      String? shared;
      try {
        shared = await const MethodChannel(
          'com.lalune/bindings',
        ).invokeMethod<String>('directory');
      } catch (_) {
        shared = null;
      }
      directory =
          (shared != null && shared.isNotEmpty)
              ? shared
              : '${(await getApplicationSupportDirectory()).path}/la-lune';
    } else {
      final home =
          Platform.environment[Platform.isWindows ? 'APPDATA' : 'HOME'];
      if (home == null || home.isEmpty) throw const FileSystemException();
      directory = '$home/.la-lune';
    }
    await Directory(directory).create(recursive: true);
    return File('$directory/max-binding.json');
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = await bindingFile();
      if (await file.exists()) {
        final data = jsonDecode(await file.readAsString());
        if (data is Map) {
          // iOS fetches TURN from the MAX session (web or native), which
          // needs the token and device id. A legacy group-only file is not
          // a usable binding.
          if (defaultTargetPlatform == TargetPlatform.iOS &&
              ((data['token'] ?? '').toString().isEmpty ||
                  (data['device_id'] ?? '').toString().isEmpty)) {
            notifyListeners();
            return;
          }
          final url = (data['group_url'] ?? '').toString();
          final id = (data['group_id'] ?? '').toString();
          final candidate = url.isNotEmpty ? url : 'https://web.max.ru/$id';
          if (_groupUrl.stringMatch(candidate) == candidate)
            groupUrl = candidate;
        }
      }
    } catch (_) {
      // An unreadable binding is simply "not bound".
    }
    notifyListeners();
  }

  /// Re-reads the binding file after an import or a backend-side change.
  Future<void> reload() async {
    _loaded = false;
    groupUrl = null;
    await load();
  }

  /// Ask the core (desktop) or the WebView (phones) for one binding.
  Future<Map<String, dynamic>?> _pick() async {
    if (Platform.isAndroid) {
      final result = await const MethodChannel(
        'com.lalune/native',
      ).invokeMethod<String>('openMaxBinding');
      return _parse(result);
    }
    if (Platform.isIOS) {
      final result = await const MethodChannel(
        'com.lalune/max-binding',
      ).invokeMethod<String>('open');
      return _parse(result);
    }
    final home = Platform.environment[Platform.isWindows ? 'APPDATA' : 'HOME'];
    if (home == null || home.isEmpty) throw const FileSystemException();
    // Десктопный помощник MAX открывает Chromium с профилем пользователя и
    // печатает выбранную группу. Старое ядро ToTS остаётся запасным путём.
    if (maxTurnHelper() != null) {
      try {
        return _parse(await pickMaxGroup());
      } on MaxTurnError catch (error) {
        throw _BindingError(error.message);
      }
    }
    final binary = Platform.isWindows ? 'tots-client.exe' : 'tots-client';
    var core = File('$home/.la-lune/$binary');
    if (Platform.isMacOS) {
      final bundle = File(Platform.resolvedExecutable).parent.parent;
      final bundled = File('${bundle.path}/Resources/cores/$binary');
      if (await bundled.exists()) core = bundled;
    }
    if (!await core.exists())
      throw const _BindingError('Установите ядро ToTS.');
    final binding = await bindingFile();
    final result = await Process.run(
      core.path,
      ['--max_connect'],
      environment: {'TOTS_MAX_BINDING': binding.path},
    );
    if (result.exitCode != 0) {
      final error = result.stderr.toString();
      if (error.contains('unexpected argument')) {
        throw const _BindingError('Обновите ядро ToTS для привязки MAX.');
      }
      if (error.contains('Cannot find Google Chrome')) {
        throw const _BindingError(
          'Установите Google Chrome, Chromium или Edge.',
        );
      }
      if (error.contains('timed out') || error.contains('was closed')) {
        return null;
      }
      throw const _BindingError('Не удалось открыть браузер для MAX.');
    }
    final text = result.stdout.toString().trim();
    return text.isEmpty ? null : _parse(text);
  }

  /// Принимает только группу: сессия MAX остаётся в браузере/WebView, поэтому
  /// токен аккаунта здесь не появляется и не сохраняется.
  Map<String, dynamic>? _parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final data = jsonDecode(raw.trim());
    if (data is! Map) throw const FormatException('MAX binding');
    final url = (data['group_url'] ?? '').toString();
    final id = (data['group_id'] ?? '').toString();
    final candidate = url.isNotEmpty ? url : 'https://web.max.ru/$id';
    if (_groupUrl.stringMatch(candidate) != candidate) {
      throw const FormatException('MAX group');
    }
    return {
      'group_url': candidate,
      'group_id': candidate.substring('https://web.max.ru/'.length),
    };
  }

  /// Runs the picker until the user accepts a group or cancels.
  ///
  /// "Нет" reopens the picker with the same saved session, so the user only
  /// chooses another group and never logs in again.
  Future<void> open(BuildContext context) async {
    if (busy) return;
    busy = true;
    notifyListeners();
    try {
      await load();
      if (!context.mounted) return;
      while (context.mounted) {
        final picked = await _pick();
        if (picked == null || !context.mounted) return;
        final accepted = await showPointDialog<bool>(
          context: context,
          builder:
              (context) => GlassAlertDialog(
                title: const Text('Оставить эту привязку?'),
                content: Text(picked['group_url'].toString()),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Нет'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Да'),
                  ),
                ],
              ),
        );
        if (accepted == null) return;
        if (!accepted) continue;
        await _save(picked);
        return;
      }
    } on _BindingError catch (error) {
      if (context.mounted) Toast.show(context, error.message, isError: true);
    } on FormatException {
      if (context.mounted) {
        Toast.show(
          context,
          defaultTargetPlatform == TargetPlatform.iOS
              ? 'Мессенджер, который ловит даже на парковке, вернул неверный адрес группы'
              : 'MAX вернул неверный адрес группы',
          isError: true,
        );
      }
    } catch (_) {
      if (context.mounted) {
        Toast.show(
          context,
          defaultTargetPlatform == TargetPlatform.iOS
              ? 'Не удалось сохранить привязку Мессенджера, который ловит даже на парковке'
              : 'Не удалось сохранить привязку MAX',
          isError: true,
        );
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static bool isGroupId(String value) =>
      _groupUrl.stringMatch('https://web.max.ru/$value') ==
      'https://web.max.ru/$value';

  Future<void> importGroup(String id) async {
    if (busy) throw StateError('MAX binding is busy');
    if (!isGroupId(id)) throw const FormatException('MAX group');
    busy = true;
    try {
      await _save({'group_url': 'https://web.max.ru/$id', 'group_id': id});
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _save(Map<String, dynamic> binding) async {
    final file = await bindingFile();
    await file.writeAsString(jsonEncode(binding), flush: true);
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['600', file.path]);
    }
    groupUrl = binding['group_url'] as String;
  }

  Future<void> unbind() async {
    final file = await bindingFile();
    if (await file.exists()) await file.delete();
    groupUrl = null;
    notifyListeners();
  }
}

class _BindingError implements Exception {
  const _BindingError(this.message);

  final String message;
}

/// MAX row inside the ToTS provider list: enable switch, worker share and the
/// bind/rebind action.
class MaxBindingActions extends StatefulWidget {
  const MaxBindingActions({
    super.key,
    MaxBinding? binding,
    required this.onEnabled,
    required this.onChanged,
  }) : _binding = binding;

  MaxBinding get binding => _binding ?? maxBinding;
  final MaxBinding? _binding;
  final ValueChanged<bool> onEnabled;
  final VoidCallback onChanged;

  @override
  State<MaxBindingActions> createState() => _MaxBindingActionsState();
}

class _MaxBindingActionsState extends State<MaxBindingActions> {
  @override
  void initState() {
    super.initState();
    widget.binding
        .load()
        .then((_) {
          if (mounted) setState(() {});
        })
        .catchError((Object _) {});
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.binding,
    builder: (context, _) {
      final binding = widget.binding;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            binding.groupUrl ?? 'Группа не выбрана',
            style: Theme.of(context).textTheme.bodySmall,
            overflow: TextOverflow.ellipsis,
            maxLines: 2,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              OutlinedButton.icon(
                onPressed:
                    binding.busy
                        ? null
                        : () async {
                          await binding.open(context);
                          if (!context.mounted) return;
                          setState(() {});
                          widget.onChanged();
                        },
                icon: const Icon(Icons.link, size: 18),
                label: Text(binding.bound ? 'Изменить привязку' : 'Привязать'),
              ),
              if (binding.bound)
                TextButton(
                  onPressed:
                      binding.busy
                          ? null
                          : () async {
                            await binding.unbind();
                            if (!context.mounted) return;
                            setState(() {});
                            widget.onEnabled(false);
                          },
                  child: const Text('Отвязать'),
                ),
            ],
          ),
          if (binding.busy) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
          ],
        ],
      );
    },
  );
}
