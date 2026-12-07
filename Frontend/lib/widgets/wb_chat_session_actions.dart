// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../utils/wb_chat_session.dart';
import 'toast.dart';

class WbChatSessionActions extends StatefulWidget {
  const WbChatSessionActions({super.key, this.forRouter = false});

  final bool forRouter;

  @override
  State<WbChatSessionActions> createState() => _WbChatSessionActionsState();
}

class _WbChatSessionActionsState extends State<WbChatSessionActions> {
  String? _account;
  bool _busy = false;
  bool _openingLogin = false;

  late final StreamSubscription<String> _saved;

  @override
  void initState() {
    super.initState();
    // Сессия сохраняется сама, как только в браузере открыта страница
    // настроек конфиденциальности: обновляем состояние без действий
    // пользователя и сразу сообщаем, что она импортирована в ядро.
    _saved = wbChatSessionSaved.stream.listen((account) {
      if (!mounted) return;
      setState(() => _account = account);
      Toast.show(context, 'Сессия ВБ Чата сохранена и импортирована');
    });
    _refresh();
    watchWbChatSession().catchError((Object _) {});
  }

  @override
  void dispose() {
    _saved.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    String? account;
    try {
      account = await wbChatAccount();
    } catch (_) {
      // The import button is available when the current session cannot be read.
    }
    if (mounted) setState(() => _account = account);
  }

  Future<void> _run(
    Future<bool> Function() action, {
    String? success,
    bool openingLogin = false,
    required String error,
  }) async {
    setState(() {
      _busy = true;
      _openingLogin = openingLogin;
    });
    try {
      if (await action()) {
        await _refresh();
        if (mounted && success != null) Toast.show(context, success);
      }
    } on FormatException {
      if (mounted) {
        Toast.show(context, 'Файл сессии ВБ Чата не подходит', isError: true);
      }
    } on PlatformException catch (exception) {
      if (mounted) {
        Toast.show(
          context,
          exception.code == 'wb_chat_webview_outdated'
              ? 'Обновите Android System WebView для входа в ВБ Чат.'
              : error,
          isError: true,
        );
      }
    } catch (_) {
      if (mounted) Toast.show(context, error, isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _openingLogin = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        spacing: 12,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          FilledButton.icon(
            onPressed: _busy
                ? null
                : () => _run(
                    openWbChatLogin,
                    openingLogin: true,
                    success: 'Сессия ВБ Чата сохранена и импортирована',
                    error: 'Не удалось войти в ВБ Чат или сохранить сессию.',
                  ),
            icon: const Icon(Icons.login),
            label: const Text('Войти в аккаунт ВБ'),
          ),
          if (_account case final account?)
            SelectableText('ID ВБ: $account')
          else
            const Text('ID ВБ: нет сессии'),
        ],
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          OutlinedButton.icon(
            onPressed: _busy || _account == null
                ? null
                : () => _run(
                    exportWbChatSession,
                    success: 'Сессия экспортирована',
                    error: 'Не удалось сохранить файл сессии',
                  ),
            icon: const Icon(Icons.save_alt),
            label: const Text('Экспорт сессии'),
          ),
          TextButton.icon(
            onPressed: _busy
                ? null
                : () => _run(
                    importWbChatSession,
                    success: 'Сессия ВБ Чата импортирована',
                    error: 'Не удалось импортировать сессию ВБ Чата',
                  ),
            icon: const Icon(Icons.file_open_outlined),
            label: const Text('Импорт сессии'),
          ),
        ],
      ),
      const SizedBox(height: 8),
      if (_busy) const LinearProgressIndicator(),
      if (_openingLogin &&
          const {
            TargetPlatform.linux,
            TargetPlatform.windows,
            TargetPlatform.macOS,
          }.contains(defaultTargetPlatform))
        const Text('Ожидаю завершения входа в Chromium.'),
      if (_account == null)
        const Text(
          'Откройте https://chat.wb.ru/profile/privacySettings в окне ВБ Чата — '
          'сессия сохранится автоматически.',
        ),
      const Text(
        'Адрес проверяется каждые 3 секунды: как только открыта страница '
        'настроек конфиденциальности, сессия сохраняется и импортируется в ToTS.',
      ),
      if (_account == null)
        const Text('Можно также импортировать файл .wb-session из ToTS.'),
      if (widget.forRouter)
        const Text(
          'Для подключения с роутера сохраните session.wb-session '
          'в каталог данных LaLune на роутере.',
        ),
    ],
  );
}
