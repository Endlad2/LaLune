import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../state/panel_deployer.dart';
import 'glass_dialog.dart';

class DeployPanelDialog extends StatefulWidget {
  const DeployPanelDialog({super.key});
  @override
  State<DeployPanelDialog> createState() => _DeployPanelDialogState();
}

class _DeployPanelDialogState extends State<DeployPanelDialog> {
  final host = TextEditingController();
  final port = TextEditingController(text: '22');
  final login = TextEditingController(text: 'root');
  final hostKey = TextEditingController();
  final password = TextEditingController();
  final privateKey = TextEditingController();
  final panelPort = TextEditingController(text: '8080');
  final panelUrl = TextEditingController();
  final image = TextEditingController(
    text: 'ghcr.io/endlad2/lalune-panel:main',
  );
  late final token = TextEditingController(text: _newToken());
  bool useKey = false;
  bool running = false;
  String? error;
  String? result;

  static String _newToken() {
    final rng = Random.secure();
    return base64Url
        .encode(List.generate(32, (_) => rng.nextInt(256)))
        .replaceAll('=', '');
  }

  @override
  void dispose() {
    for (final c in [
      host,
      port,
      login,
      hostKey,
      password,
      privateKey,
      panelPort,
      panelUrl,
      image,
      token,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> start() async {
    if (running) return;
    if (login.text.trim().isEmpty ||
        (useKey ? privateKey.text.trim().isEmpty : password.text.isEmpty) ||
        !RegExp(r'^[A-Za-z0-9_-]{24,128}$').hasMatch(token.text.trim())) {
      setState(
        () =>
            error =
                'Введите логин, данные SSH и токен панели длиной от 24 символов.',
      );
      return;
    }
    setState(() {
      running = true;
      error = null;
      result = null;
    });
    try {
      await deployPanel({
        'host': host.text.trim().replaceAll(RegExp(r'^\[|\]$'), ''),
        'port': int.tryParse(port.text) ?? 0,
        'user': login.text.trim(),
        'host_key': hostKey.text.trim(),
        'password': password.text.isEmpty ? null : password.text,
        'private_key': useKey ? privateKey.text : null,
        'panel_port': int.tryParse(panelPort.text) ?? 0,
        'panel_token': token.text.trim(),
        'panel_url': panelUrl.text.trim(),
        'panel_image': image.text.trim(),
      });
      if (mounted) {
        setState(
          () =>
              result =
                  panelUrl.text.trim().isNotEmpty
                      ? panelUrl.text.trim()
                      : 'http://127.0.0.1:${panelPort.text.trim()} на сервере',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => error = e is StateError ? e.message : e.toString());
      }
    } finally {
      if (mounted) setState(() => running = false);
    }
  }

  Widget field(
    TextEditingController c,
    String label, {
    bool secret = false,
    int lines = 1,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: c,
      enabled: !running,
      obscureText: secret,
      maxLines: lines,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !running,
    child: GlassAlertDialog(
      title: const Text('Деплой на сервер'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              field(host, 'SSH хост'),
              Row(
                children: [
                  Expanded(child: field(login, 'Логин')),
                  const SizedBox(width: 12),
                  SizedBox(width: 100, child: field(port, 'SSH порт')),
                ],
              ),
              field(hostKey, 'Публичный SSH-ключ сервера (тип и base64)'),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Войти по ключу'),
                value: useKey,
                onChanged:
                    running
                        ? null
                        : (value) => setState(() {
                          useKey = value;
                          password.clear();
                        }),
              ),
              if (useKey) field(privateKey, 'Приватный SSH-ключ', lines: 4),
              field(
                password,
                useKey ? 'Пароль ключа (если нужен)' : 'Пароль SSH',
                secret: true,
              ),
              field(panelPort, 'Порт панели на сервере'),
              field(panelUrl, 'Публичный HTTPS-адрес (необязательно)'),
              field(image, 'Docker-образ панели'),
              field(token, 'Токен панели', secret: true),
              OutlinedButton(
                onPressed:
                    running
                        ? null
                        : () =>
                            Clipboard.setData(ClipboardData(text: token.text)),
                child: const Text('Скопировать токен'),
              ),
              if (running) const LinearProgressIndicator(),
              if (result != null) SelectableText('Панель запущена: $result'),
              if (error != null)
                SelectableText(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: running ? null : () => Navigator.pop(context),
          child: const Text('Закрыть'),
        ),
        FilledButton(
          onPressed: running ? null : start,
          child: const Text('Установить'),
        ),
      ],
    ),
  );
}
