// SPDX-License-Identifier: Apache-2.0
//
// Импорт и экспорт привязок аккаунтов (формат rawline).
//
// На iOS вход в VK/MAX и импорт привязок живут в одном месте — кнопке
// «Управление привязками». Внутри неё: импорт (второе устройство по QR,
// LaLune Auth, скрипт Safari), экспорт QR и статус текущих привязок.
//
import 'dart:convert';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state/providers.dart';
import '../state/vk_notifier.dart';
import '../utils/wb_chat_session.dart';
import '../widgets/glass_card.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/max_binding_actions.dart';
import '../widgets/point_dialog.dart';
import '../widgets/qr_scanner_dialog.dart';
import '../widgets/toast.dart';

/// Инструкция и скрипт для Safari.
const _safariRepoUrl = 'https://github.com/ttrroyy/rawline_ios_account';
const _safariScriptUrl = 'https://13.143.161.84:8446/safari/lalune_account.js';
const _safariShortcutUrl =
    'https://github.com/ttrroyy/rawline_ios_account/releases/latest/download/rawline_account.shortcut';

bool get _isIos => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// User-facing binding names. These are deliberately descriptive instead of
/// the provider names used in technical settings.
const String _vkBindingName = 'Мессенджер Пашки';
const String _maxBindingName = 'Мессенджер который нигде не ловит';

/// Кнопка «Управление привязками» для страницы настроек.
class BindingManagerButton extends StatelessWidget {
  final VoidCallback onTap;

  const BindingManagerButton({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GlassCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Row(
        children: [
          const Icon(
            Icons.manage_accounts_outlined,
            color: Colors.white,
            size: 20,
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: Text(
              'Управление привязками',
              style: TextStyle(
                color: Colors.white,
                fontSize: 14.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Icon(Icons.chevron_right, color: Colors.white.withOpacity(0.55)),
        ],
      ),
    );
  }
}

/// Показывает окно управления привязками (импорт/экспорт/статусы).
Future<void> showBindingManagerDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  await showPointDialog<void>(
    context: context,
    builder: (_) => const _BindingManagerDialog(),
  );
}

/// Совместимость со старым вызовом из настроек.
Future<void> showBindingImportDialog(
  BuildContext context, [
  WidgetRef? ref,
]) async {
  await showPointDialog<void>(
    context: context,
    builder: (_) => const _BindingImportDialog(),
  );
}

/// Показывает окно экспорта привязок.
Future<void> showBindingExportDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  var hasVk = ref.read(vkProvider).hasToken;
  var hasMax = maxBinding.bound;
  final api = ref.read(apiClientProvider);
  if (api.isLocalhost) {
    try {
      final state = await api.getJson('/bindings/state');
      hasVk = state['vk'] is Map && (state['vk'] as Map)['bound'] == true;
      hasMax = state['max'] is Map && (state['max'] as Map)['bound'] == true;
    } catch (_) {
      // Android/desktop backends do not expose /bindings/state.
    }
  }
  if (!hasVk && !hasMax) {
    Toast.show(context, 'Нет аккаунтов для экспорта', isError: true);
    return;
  }
  if (!context.mounted) return;
  await showPointDialog<void>(
    context: context,
    builder: (_) => _BindingExportDialog(hasVk: hasVk, hasMax: hasMax),
  );
}

/// Сообщение об успешном импорте: перечисляет все текущие привязки.
String bindingSuccessMessage(Object? bound) {
  bool flag(String key) {
    if (bound is! Map) return false;
    final entry = bound[key];
    if (entry is Map) return entry['bound'] == true;
    return entry == true;
  }

  final names = <String>[];
  if (flag('vk')) names.add(_vkBindingName);
  if (flag('max')) names.add(_maxBindingName);
  if (flag('wb')) names.add('ВБ');
  return names.isEmpty
      ? 'Привязки сохранены'
      : 'Привязано: ${names.join(', ')}';
}

// ============================================================================
//  Управление привязками
// ============================================================================

class _BindingManagerDialog extends ConsumerStatefulWidget {
  const _BindingManagerDialog();

  @override
  ConsumerState<_BindingManagerDialog> createState() =>
      _BindingManagerDialogState();
}

class _BindingManagerDialogState extends ConsumerState<_BindingManagerDialog> {
  bool _loading = true;
  bool _vkBound = false;
  bool _maxBound = false;
  bool _wbBound = false;
  String _vkUser = '';
  String _maxGroup = '';

  @override
  void initState() {
    super.initState();
    maxBinding.addListener(_onBindingChanged);
    _load();
  }

  @override
  void dispose() {
    maxBinding.removeListener(_onBindingChanged);
    super.dispose();
  }

  void _onBindingChanged() {
    if (mounted) _load();
  }

  Future<void> _load() async {
    var vkBound = ref.read(vkProvider).hasToken;
    var maxBound = maxBinding.bound;
    var wbBound = false;
    try {
      wbBound = await wbChatAccount() != null;
    } catch (_) {
      wbBound = false;
    }
    var vkUser = '';
    var maxGroup = '';
    final api = ref.read(apiClientProvider);
    if (api.isLocalhost) {
      try {
        final state = await api.getJson('/bindings/state');
        final vk = state['vk'];
        final max = state['max'];
        final wb = state['wb'];
        if (vk is Map) {
          vkBound = vk['bound'] == true;
          vkUser = (vk['user'] ?? '').toString();
        }
        if (max is Map) {
          maxBound = max['bound'] == true;
          maxGroup = (max['group_id'] ?? '').toString();
        }
        if (wb is Map) wbBound = wb['bound'] == true;
      } catch (_) {
        // Fall back to the locally known state.
      }
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _vkBound = vkBound;
      _maxBound = maxBound;
      _wbBound = wbBound;
      _vkUser = vkUser;
      _maxGroup = maxGroup;
    });
  }

  Future<void> _openImport() async {
    await showPointDialog<void>(
      context: context,
      builder: (_) => const _BindingImportDialog(),
    );
    if (!mounted) return;
    ref.read(vkProvider.notifier).refresh();
    await maxBinding.reload();
    await _load();
  }

  Future<void> _openExport() async {
    await showBindingExportDialog(context, ref);
  }

  @override
  Widget build(BuildContext context) {
    final canExport = _vkBound || _maxBound;
    return GlassDialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.manage_accounts_outlined,
                    size: 20,
                    color: Colors.white,
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Управление привязками',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Закрыть',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              _GlassActionButton(
                icon: Icons.login,
                title: 'Импорт привязок',
                subtitle: 'Второе устройство, LaLune Auth или скрипт Safari',
                onTap: _openImport,
              ),
              const SizedBox(height: 10),
              _GlassActionButton(
                icon: Icons.save_alt,
                title: 'Экспорт привязок',
                subtitle:
                    canExport
                        ? 'QR-код для переноса на другое устройство'
                        : 'Сначала привяжите хотя бы один аккаунт',
                onTap: canExport ? _openExport : null,
              ),
              const SizedBox(height: 20),
              Text(
                'ТЕКУЩИЕ ПРИВЯЗКИ',
                style: TextStyle(
                  fontSize: 10.5,
                  letterSpacing: 0.7,
                  fontWeight: FontWeight.w700,
                  color: Colors.white.withOpacity(0.4),
                ),
              ),
              const SizedBox(height: 10),
              if (_loading)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Center(
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white.withOpacity(0.7),
                      ),
                    ),
                  ),
                )
              else ...[
                _BindingStatusRow(
                  icon: Icons.chat_bubble_outline,
                  title: _maxBindingName,
                  subtitle:
                      _maxBound
                          ? (_maxGroup.isEmpty
                              ? 'Привязан'
                              : 'Привязан · группа $_maxGroup')
                          : 'Не привязан',
                  bound: _maxBound,
                ),
                const SizedBox(height: 8),
                _BindingStatusRow(
                  icon: Icons.alternate_email,
                  title: _vkBindingName,
                  subtitle:
                      _vkBound
                          ? (_vkUser.isEmpty
                              ? 'Привязан'
                              : 'Привязан · аккаунт $_vkUser')
                          : 'Не привязан',
                  bound: _vkBound,
                ),
                const SizedBox(height: 8),
                _BindingStatusRow(
                  icon: Icons.shopping_bag_outlined,
                  title: 'ВБ Чат',
                  subtitle: _wbBound ? 'Привязан' : 'Не привязан',
                  bound: _wbBound,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _BindingStatusRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool bound;

  const _BindingStatusRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.bound,
  });

  @override
  Widget build(BuildContext context) {
    final color =
        bound ? const Color(0xFF2FBF71) : Colors.white.withOpacity(0.35);
    return GlassCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.62),
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          Icon(
            bound ? Icons.check_circle : Icons.radio_button_unchecked,
            size: 18,
            color: color,
          ),
        ],
      ),
    );
  }
}

class _GlassActionButton extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback? onTap;
  final bool large;

  const _GlassActionButton({
    required this.icon,
    required this.title,
    this.subtitle,
    this.onTap,
    this.large = false,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final foreground = Colors.white.withOpacity(enabled ? 1.0 : 0.42);
    return Opacity(
      opacity: enabled ? 1 : 0.65,
      child: GlassCard(
        onTap: onTap,
        padding: EdgeInsets.symmetric(
          horizontal: 16,
          vertical: large ? 20 : 14,
        ),
        child: Row(
          children: [
            Icon(icon, size: large ? 22 : 19, color: foreground),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: foreground,
                      fontSize: large ? 15.5 : 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      subtitle!,
                      style: TextStyle(
                        color: Colors.white.withOpacity(enabled ? 0.58 : 0.35),
                        fontSize: 11.5,
                        height: 1.3,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Icon(
              Icons.chevron_right,
              color: Colors.white.withOpacity(enabled ? 0.5 : 0.2),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
//  Импорт привязок
// ============================================================================

class _BindingImportDialog extends ConsumerStatefulWidget {
  const _BindingImportDialog();

  @override
  ConsumerState<_BindingImportDialog> createState() =>
      _BindingImportDialogState();
}

class _BindingImportDialogState extends ConsumerState<_BindingImportDialog> {
  bool _busy = false;
  String? _busyLabel;

  Future<void> _run(String label, Future<bool> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = label;
    });
    var imported = false;
    try {
      imported = await action();
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = null;
        });
      }
    }
    if (imported && mounted) Navigator.pop(context);
  }

  Future<void> _secondDevice() {
    return _run('Открываю сканер…', () async {
      final raw = await showQrScannerDialog(
        context,
        hint:
            'Как получить QR: на втором устройстве откройте LaLune → '
            'Настройки → «Управление привязками» → «Экспорт привязок».',
        description: 'Наведите камеру на QR-код с привязками аккаунтов.',
      );
      if (!mounted || raw == null) return false;
      final data = decodeBindingQr(raw);
      if (data == null) {
        if (mounted) {
          Toast.show(context, 'Не удалось прочитать привязки', isError: true);
        }
        return false;
      }
      return applyBindingFile(data, ref, context);
    });
  }

  Future<void> _laluneAuth() {
    return _run('Подключаю LaLune Auth…', () async {
      final api = ref.read(apiClientProvider);
      if (!api.isLocalhost) {
        if (mounted) {
          Toast.show(context, 'Нужен локальный бэкенд', isError: true);
        }
        return false;
      }
      String? profile;
      try {
        final started = await api.postJson(
          '/lalune-auth/start',
          {},
          timeout: const Duration(seconds: 110),
        );
        final url = started['url'];
        if (url is! String || url.isEmpty) {
          throw StateError('lalune auth url');
        }
        profile = await const MethodChannel(
          'com.lalune/lalune-auth',
        ).invokeMethod<String>('open', url);
      } catch (_) {
        if (mounted) {
          Toast.show(
            context,
            'Не удалось запустить LaLune Auth',
            isError: true,
          );
        }
        profile = null;
      } finally {
        try {
          await api.postJson('/lalune-auth/finish', {});
        } catch (_) {
          // The temporary Soar profile may already be disconnected.
        }
      }
      if (!mounted || profile == null || profile.trim().isEmpty) return false;
      final data = decodeBindingQr(profile);
      if (data == null) {
        if (mounted) {
          Toast.show(
            context,
            'Сайт вернул некорректные привязки',
            isError: true,
          );
        }
        return false;
      }
      return applyBindingFile(data, ref, context);
    });
  }

  Future<void> _safariScript() async {
    await showPointDialog<void>(
      context: context,
      builder: (_) => const _SafariScriptDialog(),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GlassDialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.login, size: 20, color: Colors.white),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Импорт привязок',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Закрыть',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                'Выберите способ импорта привязок аккаунтов.',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.86),
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 16),
              _GlassActionButton(
                icon: Icons.qr_code_scanner_rounded,
                title: 'Второе устройство',
                subtitle:
                    'Отсканируйте QR-код, показанный на другом устройстве',
                large: true,
                onTap: _busy ? null : _secondDevice,
              ),
              if (_isIos) ...[
                const SizedBox(height: 10),
                _GlassActionButton(
                  icon: Icons.public,
                  title: 'LaLune Auth',
                  subtitle:
                      'Вход в $_maxBindingName и $_vkBindingName на сайте LaLune',
                  large: true,
                  onTap: _busy ? null : _laluneAuth,
                ),
                const SizedBox(height: 10),
                _GlassActionButton(
                  icon: Icons.shortcut,
                  title: 'Скрипт Safari',
                  subtitle: 'Скрипт и инструкция для iPhone / iPad',
                  large: true,
                  onTap: _busy ? null : _safariScript,
                ),
              ],
              if (_busy) ...[
                const SizedBox(height: 16),
                Row(
                  children: [
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _busyLabel ?? 'Подождите…',
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.75),
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
//  Скрипт Safari
// ============================================================================

class _SafariScriptDialog extends StatelessWidget {
  const _SafariScriptDialog();

  Future<void> _open(BuildContext context, String url) async {
    try {
      if (await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } catch (_) {
      // The launcher can fail before it returns a result.
    }
    if (context.mounted) {
      Toast.show(context, 'Не удалось открыть ссылку', isError: true);
    }
  }

  Widget _section(BuildContext context, String title, List<String> lines) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          for (final line in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                line,
                style: TextStyle(
                  color: Colors.white.withOpacity(0.78),
                  fontSize: 12,
                  height: 1.35,
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GlassDialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.shortcut, size: 20, color: Colors.white),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Скрипт Safari',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Закрыть',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Аккаунт для LaLune на iPhone и iPad. Нужен Safari.',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.86),
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 16),
              _section(context, 'Один раз', const [
                '1. Настройки → Приложения → Команды → Дополнения → включите «Разрешить запуск сценариев». На iOS 17 и старше: Настройки → Команды → Дополнения.',
                '2. Скачайте скрипт по ссылке ниже (откроется в Safari) и скопируйте весь текст.',
                '3. В приложении «Команды» создайте команду «LaLune»: действие «Запустить JavaScript на веб-странице» — вставьте скрипт; затем действие «Открыть URL» — передайте в него «Результат JavaScript». Разрешите открытие LaLune.',
              ]),
              _section(context, 'Мессенджер который нигде не ловит', const [
                '1. Войдите в его веб-версию в Safari и откройте группу для звонков.',
                '2. «Поделиться» → LaLune. Если iOS спросит про доступ, разрешите.',
                '3. LaLune импортирует привязки автоматически.',
              ]),
              _section(context, 'Первый мессенджер Пашки', const [
                '1. Войдите на его сайт в Safari.',
                '2. «Поделиться» → LaLune. Откроется страница выдачи доступа.',
                '3. Вернитесь в Safari и нажмите «Разрешить». Может открыться страница с ошибкой, например «405 Not Allowed». Это нормально, продолжайте прямо на ней.',
                '4. На открывшейся странице ещё раз «Поделиться» → LaLune.',
                '5. LaLune импортирует привязки автоматически.',
              ]),
              _section(context, 'Не получилось?', const [
                '• Команды нет в «Поделиться»: пролистайте меню до самого низа.',
                '• «Скриптовые действия выключены»: включите переключатель из раздела «Один раз».',
                '• «Откройте страницу сервиса, в котором вы вошли», хотя вы вошли: у вас старая команда. Удалите её и создайте заново по свежему скрипту.',
                '• Команда зависла: остановите её, обновите страницу и запустите снова.',
                '• Аккаунт перестал работать: вход устарел, добавьте аккаунт заново.',
              ]),
              Text(
                'Скрипт передаёт ключ от аккаунта только в LaLune на этом '
                'устройстве. С этим ключом можно читать сообщения и писать от '
                'вашего имени, поэтому никому не отправляйте профиль привязок.',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.55),
                  fontSize: 11,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 14),
              _GlassActionButton(
                icon: Icons.description_outlined,
                title: 'Открыть скрипт LaLune',
                subtitle: 'lalune_account.js · LaLune Auth',
                onTap: () => _open(context, _safariScriptUrl),
              ),
              const SizedBox(height: 8),
              _GlassActionButton(
                icon: Icons.link,
                title: 'Инструкция rawline_ios_account',
                subtitle: 'Оригинальный репозиторий и команда',
                onTap: () => _open(context, _safariRepoUrl),
              ),
              const SizedBox(height: 8),
              _GlassActionButton(
                icon: Icons.download_outlined,
                title: 'Команда rawline_account',
                subtitle: 'Файл команды из оригинального репозитория',
                onTap: () => _open(context, _safariShortcutUrl),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Закрыть'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
//  Экспорт привязок
// ============================================================================

class _BindingExportDialog extends ConsumerStatefulWidget {
  final bool hasVk;
  final bool hasMax;
  const _BindingExportDialog({required this.hasVk, required this.hasMax});

  @override
  ConsumerState<_BindingExportDialog> createState() =>
      _BindingExportDialogState();
}

class _BindingExportDialogState extends ConsumerState<_BindingExportDialog> {
  bool _selectVk = false;
  bool _selectMax = false;
  bool _busy = false;
  String? _qrData;

  @override
  void initState() {
    super.initState();
    _selectVk = widget.hasVk;
    _selectMax = widget.hasMax;
  }

  Future<void> _export() async {
    final selectVk = _selectVk;
    final selectMax = _selectMax;
    setState(() {
      _busy = true;
      _qrData = null;
    });
    try {
      final data = <String, dynamic>{'rawline_accounts': 1};
      final api = ref.read(apiClientProvider);
      if (!api.isLocalhost) throw StateError('Local backend required');
      final exported = await api.getJson('/bindings/export');
      if (selectVk) {
        final vk = exported['vk'];
        if (vk is List && vk.isNotEmpty) {
          data['vk'] = vk;
        } else {
          throw StateError('VK token unavailable');
        }
      }
      if (selectMax) {
        final max = exported['max'];
        if (max is! List || max.isEmpty || max.first is! Map) {
          throw StateError('MAX binding unavailable');
        }
        final entry = max.first as Map;
        if ((entry['token'] ?? '').toString().isEmpty ||
            (entry['device_id'] ?? '').toString().isEmpty ||
            (entry['group'] ?? '').toString().isEmpty) {
          throw StateError('MAX binding incomplete');
        }
        data['max'] = max;
      }
      if (!mounted) return;
      setState(() => _qrData = jsonEncode(data));
    } catch (_) {
      if (mounted) {
        Toast.show(context, 'Не удалось подготовить экспорт', isError: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toggleAll(bool? value) {
    setState(() {
      _qrData = null;
      _selectVk = value == true && widget.hasVk;
      _selectMax = value == true && widget.hasMax;
    });
  }

  @override
  Widget build(BuildContext context) {
    final hasAny = _selectVk || _selectMax;
    final allSelected =
        hasAny &&
        (!widget.hasVk || _selectVk) &&
        (!widget.hasMax || _selectMax);

    return GlassDialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.save_alt, size: 20, color: Colors.white),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Экспорт привязок',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Закрыть',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                'Выберите привязки для переноса. Показывайте QR-код только '
                'устройству, на которое переносите аккаунт.',
                style: TextStyle(color: Colors.white.withOpacity(0.86)),
              ),
              const SizedBox(height: 16),
              CheckboxListTile(
                value: _selectVk,
                activeColor: const Color(0xFF2FBF71),
                title: const Text(
                  _vkBindingName,
                  style: TextStyle(color: Colors.white),
                ),
                subtitle: Text(
                  widget.hasVk
                      ? 'Аккаунт подключён'
                      : 'Нет подключённого аккаунта',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.5),
                    fontSize: 11,
                  ),
                ),
                onChanged:
                    !_busy && widget.hasVk
                        ? (v) => setState(() {
                          _selectVk = v ?? false;
                          _qrData = null;
                        })
                        : null,
                controlAffinity: ListTileControlAffinity.leading,
              ),
              CheckboxListTile(
                value: _selectMax,
                activeColor: const Color(0xFF2FBF71),
                title: const Text(
                  _maxBindingName,
                  style: TextStyle(color: Colors.white),
                ),
                subtitle: Text(
                  widget.hasMax
                      ? 'Аккаунт $_maxBindingName: токен, устройство и группа'
                      : 'Нет привязанного аккаунта',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.5),
                    fontSize: 11,
                  ),
                ),
                onChanged:
                    !_busy && widget.hasMax
                        ? (v) => setState(() {
                          _selectMax = v ?? false;
                          _qrData = null;
                        })
                        : null,
                controlAffinity: ListTileControlAffinity.leading,
              ),
              const Divider(color: Colors.white24),
              Row(
                children: [
                  const Text(
                    'Выбрать всё',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  Checkbox(
                    value: allSelected,
                    onChanged: _busy ? null : _toggleAll,
                    activeColor: const Color(0xFF2FBF71),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _busy || !hasAny ? null : _export,
                  icon:
                      _busy
                          ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : const Icon(Icons.file_download, size: 18),
                  label: Text(_busy ? 'Экспорт...' : 'Экспортировать'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: BorderSide(color: Colors.white.withOpacity(0.2)),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
              if (_qrData != null) ...[
                const SizedBox(height: 16),
                const Text(
                  'QR-код для сканирования на другом устройстве',
                  style: TextStyle(color: Colors.white, fontSize: 12.5),
                ),
                const SizedBox(height: 8),
                Center(
                  child: QrImageView(
                    data: _qrData!,
                    version: QrVersions.auto,
                    size: 220,
                    backgroundColor: Colors.white,
                    errorStateBuilder:
                        (_, _) => const Text(
                          'Не удалось создать QR-код для выбранных привязок.',
                        ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Отсканируйте этот QR-код на другом устройстве в разделе '
                  '«Управление привязками» → «Импорт привязок» → «Второе '
                  'устройство».',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.6),
                    fontSize: 11.5,
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Закрыть'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
//  Разбор и применение привязок
// ============================================================================

/// QR экспорта содержит JSON, а внешний импорт также принимает Base64.
Map<String, dynamic>? decodeBindingQr(String value) {
  final text = value.trim();
  try {
    final decoded = jsonDecode(
      text.startsWith('{') ? text : utf8.decode(base64Decode(text)),
    );
    if (decoded is Map<String, dynamic> &&
        (decoded['vk'] is List || decoded['max'] is List)) {
      return decoded;
    }
  } on FormatException {
    return null;
  }
  return null;
}

Iterable<String> _bindingValues(Object? entries, String key) sync* {
  if (entries is! List) return;
  for (final entry in entries) {
    if (entry is Map && entry[key] is String) {
      final value = entry[key] as String;
      if (value.trim().isNotEmpty) yield value.trim();
    }
  }
}

Future<bool> applyBindingFile(
  Map<String, dynamic> data,
  WidgetRef ref,
  BuildContext context,
) async {
  final api = ref.read(apiClientProvider);
  if (_isIos) {
    if (!api.isLocalhost) {
      if (context.mounted) {
        Toast.show(context, 'Нужен локальный бэкенд', isError: true);
      }
      return false;
    }
    try {
      final result = await api.postJson('/bindings/import', data);
      ref.read(vkProvider.notifier).refresh();
      await maxBinding.reload();
      if (context.mounted) {
        Toast.show(
          context,
          bindingSuccessMessage(result['bound']),
          isError: result['ok'] != true,
        );
      }
      return result['ok'] == true;
    } catch (_) {
      if (context.mounted) {
        Toast.show(context, 'Не удалось импортировать привязки', isError: true);
      }
      return false;
    }
  }

  final token = _bindingValues(data['vk'], 'token').lastOrNull;
  final group =
      _bindingValues(
        data['max'],
        'group',
      ).where(MaxBinding.isGroupId).lastOrNull;
  final vk = token == null ? null : ref.read(vkProvider.notifier);
  var imported = 0;
  var failed = false;

  if (token != null) {
    try {
      if (!api.isLocalhost) throw StateError('Local backend required');
      await api.postJson('/vk/token/submit', {'token': token});
      vk?.refresh();
      imported++;
    } catch (_) {
      failed = true;
    }
  }
  if (group != null) {
    try {
      await maxBinding.importGroup(group);
      imported++;
    } catch (_) {
      failed = true;
    }
  }
  if (context.mounted) {
    Toast.show(
      context,
      imported == 0
          ? 'Не удалось импортировать привязки'
          : failed
          ? 'Импортировано привязок: $imported. Остальные не удалось сохранить.'
          : 'Импортировано привязок: $imported',
      isError: failed || imported == 0,
    );
  }
  return imported > 0 && !failed;
}
