// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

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

  @override
  void initState() {
    super.initState();
    _refresh();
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
            onPressed:
                _busy
                    ? null
                    : () => _run(
                      openWbChatLogin,
                      openingLogin: true,
                      error: 'Не удалось открыть окно входа в ВБ Чат.',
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
      OutlinedButton.icon(
        onPressed:
            _busy || _account == null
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
        onPressed:
            _busy
                ? null
                : () => _run(
                  importWbChatSession,
                  success: 'Сессия ВБ Чата импортирована',
                  error: 'Не удалось импортировать сессию ВБ Чата',
                ),
        icon: const Icon(Icons.file_open_outlined),
        label: const Text('Импорт сессии'),
      ),
      if (_busy) const LinearProgressIndicator(),
      if (_openingLogin &&
          const {
            TargetPlatform.linux,
            TargetPlatform.windows,
            TargetPlatform.macOS,
          }.contains(defaultTargetPlatform))
        const Text(
          'Открываю Chromium. При первом запуске Playwright скачает браузер.',
        ),
      if (_account == null)
        const Text(
          'Вход в браузере не привязывает аккаунт к LaLune. '
          'Чтобы подключить аккаунт, импортируйте файл .wb-session из ToTS.',
        ),
      if (widget.forRouter)
        const Text(
          'Для подключения с роутера сохраните session.wb-session '
          'в каталог данных LaLune на роутере.',
        ),
    ],
  );
}
