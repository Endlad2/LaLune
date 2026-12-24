// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/vk_token_state.dart';
import '../state/vk_notifier.dart';
import 'glass_dialog.dart';
import 'point_dialog.dart';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;

/// Окно входа в аккаунт.
///
/// Открывается сразу после нажатия «Войти» и показывает, что происходит:
/// проверку браузера, скачивание (~120 МиБ на новой машине), ожидание входа и
/// причину отказа. Раньше между нажатием и появлением браузера не было ничего
/// видимого — на новой машине это минуты молчания, а при ошибке (например, нет
/// DISPLAY под pkexec) вообще ни следа.
///
/// Возвращает true, если токен получен.
Future<bool> showVkLoginDialog(BuildContext context) async {
  final result = await showPointDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const _VkLoginDialog(),
  );
  return result ?? false;
}

class _VkLoginDialog extends ConsumerStatefulWidget {
  const _VkLoginDialog();

  @override
  ConsumerState<_VkLoginDialog> createState() => _VkLoginDialogState();
}

class _VkLoginDialogState extends ConsumerState<_VkLoginDialog> {
  bool _closing = false;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    // Запуск входа — из окна, а не до него: так окно появляется сразу после
    // нажатия, ещё до ответа backend. Ошибка запуска тоже видна здесь.
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  Future<void> _start() async {
    if (_started || !mounted) return;
    _started = true;
    final vk = ref.read(vkProvider);
    // Уже идёт (например, окно открыли повторно) — не плодим второй вход.
    if (vk.fetching || vk.hasToken) return;
    await ref.read(vkProvider.notifier).login();
  }

  /// Закрывает окно один раз: и по готовности, и по кнопке.
  void _close(bool value) {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final vk = ref.watch(vkProvider);

    // Токен пришёл — окно больше не нужно.
    if (vk.hasToken) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _close(true);
      });
    }

    // Отказ показываем только после того, как вход действительно пытались
    // начать: иначе окно открывалось бы с прошлой ошибкой на экране.
    final failed = _started && !vk.fetching && !vk.hasToken && vk.message.isNotEmpty;
    final percent = vk.progress.clamp(0, 100).toInt();

    return GlassDialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    failed ? Icons.error_outline : Icons.login,
                    size: 20,
                    color: failed ? Colors.redAccent : Colors.white,
                  ),
                  const SizedBox(width: 10),
                  Text(
                    failed
                        ? 'Вход в аккаунт не выполнен'
                        : defaultTargetPlatform == TargetPlatform.iOS
                            ? 'Вход в Мессенджер Пашки'
                            : 'Вход в ВК',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                _statusText(vk),
                style: TextStyle(
                  color: Colors.white.withOpacity(0.86),
                  fontSize: 13,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 16),
              if (!failed) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    // Процент известен не всегда (установщик браузера не
                    // сообщает его), поэтому нулевой процент показываем как
                    // бегущую полосу, а не как «ничего не происходит».
                    value: percent > 0 ? percent / 100 : null,
                    minHeight: 6,
                    backgroundColor: Colors.white.withOpacity(0.12),
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      Color(0xFF6EE7B7),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  percent > 0 ? '$percent%' : 'Подготовка…',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.55),
                    fontSize: 11,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'Окно браузера откроется автоматически. Не закрывайте его до '
                  'завершения входа.',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.45),
                    fontSize: 11,
                    height: 1.3,
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => _close(false),
                  child: Text(
                    failed ? 'Закрыть' : 'Свернуть',
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Что показать пользователю прямо сейчас.
  ///
  /// Текст берётся у фетчера, поэтому в окне видно и «скачиваю браузер», и
  /// «нет графической сессии» — без догадок со стороны интерфейса.
  String _statusText(VkTokenState vk) {
    if (vk.message.trim().isNotEmpty) return vk.message;
    if (vk.fetching)
      return defaultTargetPlatform == TargetPlatform.iOS
          ? 'Готовлю вход в Мессенджер Пашки…'
          : 'Готовлю вход в ВК…';
    return 'Ожидаю запуска подготовки входа…';
  }
}
