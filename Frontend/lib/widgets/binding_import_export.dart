// SPDX-License-Identifier: Apache-2.0
//
// Импорт и экспорт привязок аккаунтов (формат rawline).
//
import 'dart:convert';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state/providers.dart';
import '../state/vk_notifier.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/max_binding_actions.dart';
import '../widgets/point_dialog.dart';
import '../widgets/qr_scanner_dialog.dart';
import '../widgets/toast.dart';

/// Инструкция по получению привязок через Safari.
const _safariInstructionUrl = 'https://github.com/ttrroyy/rawline_ios_account';

/// Показывает модалку импорта привязок. Вызывается в начале настроек.
Future<void> showBindingImportDialog(BuildContext context) async {
  await showPointDialog<void>(
    context: context,
    builder: (_) => const _BindingImportDialog(),
  );
}

/// Показывает модалку экспорта привязок. Доступна, если вошёл хотя бы в один
/// аккаунт (ВК/Мессенджер Паши или MAX/Мессенджер, который ловит даже на
/// парковке).
Future<void> showBindingExportDialog(
  BuildContext context,
  WidgetRef ref,
) async {
  final vk = ref.read(vkProvider);
  final hasVk = vk.hasToken && ref.read(apiClientProvider).isLocalhost;
  final hasMax = maxBinding.bound;
  if (!hasVk && !hasMax) {
    Toast.show(context, 'Нет аккаунтов для экспорта', isError: true);
    return;
  }
  await showPointDialog<void>(
    context: context,
    builder: (_) => _BindingExportDialog(hasVk: hasVk, hasMax: hasMax),
  );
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
  String _mode = 'device'; // 'device' | 'safari'

  bool _busy = false;

  Future<void> _readBinding({required bool scan}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final value =
          scan
              ? await showQrScannerDialog(
                context,
                description: 'Отсканируйте QR-код с привязками аккаунтов.',
              )
              : (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      if (!mounted || value == null) return;
      final data = decodeBindingQr(value);
      if (data == null) {
        Toast.show(context, 'Не удалось прочитать привязки', isError: true);
        return;
      }
      if (await applyBindingFile(data, ref, context) && mounted) {
        Navigator.pop(context);
      }
    } on PlatformException {
      if (mounted) {
        Toast.show(context, 'Не удалось прочитать привязки', isError: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openSafari() async {
    try {
      if (await launchUrl(
        Uri.parse(_safariInstructionUrl),
        mode: LaunchMode.externalApplication,
      ))
        return;
    } catch (_) {
      // The launcher can fail before it returns a result.
    }
    if (mounted) {
      Toast.show(context, 'Не удалось открыть Safari', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;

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
                  const Icon(Icons.login, size: 20, color: Colors.white),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Импортировать привязки',
                      style: const TextStyle(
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
              _modeTile(
                title: 'Импорт с другого устройства',
                subtitle:
                    supportsQrScanner
                        ? 'Отсканируйте QR-код из раздела «Экспорт привязок» '
                            'на другом устройстве.'
                        : 'Скопируйте содержимое QR-кода в буфер обмена.',
                selected: _mode == 'device',
                onTap: () => setState(() => _mode = 'device'),
              ),
              const SizedBox(height: 8),
              if (isIos)
                _modeTile(
                  title: 'Вход через Safari',
                  subtitle: 'Откройте инструкцию и скопируйте данные привязки.',
                  selected: _mode == 'safari',
                  onTap: () => setState(() => _mode = 'safari'),
                ),
              const SizedBox(height: 16),
              if (_mode == 'device') ...[
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed:
                        _busy
                            ? null
                            : () => _readBinding(scan: supportsQrScanner),
                    icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                    label: Text(
                      supportsQrScanner
                          ? 'Открыть сканер QR'
                          : 'Вставить привязки',
                    ),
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
              ],
              if (_mode == 'safari') ...[
                Text(
                  'Вернитесь в LaLune и вставьте скопированные привязки.',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.7),
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _openSafari,
                    icon: const Icon(Icons.open_in_new, size: 18),
                    label: const Text('Открыть в Safari'),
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
                const SizedBox(height: 8),
                Center(
                  child: TextButton(
                    onPressed: _busy ? null : () => _readBinding(scan: false),
                    child: const Text('Вставить привязки'),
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

  Widget _modeTile({
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color:
              selected
                  ? const Color(0xFF2FBF71).withOpacity(0.18)
                  : Colors.white.withOpacity(0.02),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color:
                selected
                    ? const Color(0xFF2FBF71).withOpacity(0.55)
                    : Colors.white.withOpacity(0.08),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                  size: 18,
                  color:
                      selected
                          ? const Color(0xFF2FBF71)
                          : Colors.white.withOpacity(0.4),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              style: TextStyle(
                color: Colors.white.withOpacity(0.6),
                fontSize: 12,
              ),
            ),
          ],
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
  String? _qrBase64;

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
      _qrBase64 = null;
    });
    try {
      final data = <String, dynamic>{'rawline_accounts': 1};
      if (selectVk) {
        final api = ref.read(apiClientProvider);
        if (!api.isLocalhost) throw StateError('Local backend required');
        final raw = await api.getJson('/vk/token/raw');
        final token = raw['token'];
        if (token is! String || token.trim().isEmpty) {
          throw StateError('VK token unavailable');
        }
        data['vk'] = [
          {'token': token},
        ];
      }
      if (selectMax) {
        final groupUrl = maxBinding.groupUrl;
        if (groupUrl == null) throw StateError('MAX group unavailable');
        data['max'] = [
          {'group': Uri.parse(groupUrl).pathSegments.single},
        ];
      }
      if (!mounted) return;
      final encoded = base64Encode(utf8.encode(jsonEncode(data)));
      setState(() => _qrBase64 = encoded);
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
      _qrBase64 = null;
      _selectVk = value == true && widget.hasVk;
      _selectMax = value == true && widget.hasMax;
    });
  }

  @override
  Widget build(BuildContext context) {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final maxLabel =
        isIos ? 'Мессенджер, который ловит даже на парковке' : 'MAX';
    final vkLabel = isIos ? 'Мессенджер Паши' : 'ВКонтакте';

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
                  Expanded(
                    child: Text(
                      'Экспорт привязок',
                      style: const TextStyle(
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
                title: Text(
                  vkLabel,
                  style: const TextStyle(color: Colors.white),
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
                          _qrBase64 = null;
                        })
                        : null,
                controlAffinity: ListTileControlAffinity.leading,
              ),
              CheckboxListTile(
                value: _selectMax,
                activeColor: const Color(0xFF2FBF71),
                title: Text(
                  maxLabel,
                  style: const TextStyle(color: Colors.white),
                ),
                subtitle: Text(
                  widget.hasMax
                      ? 'Переносится группа MAX. На новом устройстве потребуется вход.'
                      : 'Нет привязанной группы',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.5),
                    fontSize: 11,
                  ),
                ),
                onChanged:
                    !_busy && widget.hasMax
                        ? (v) => setState(() {
                          _selectMax = v ?? false;
                          _qrBase64 = null;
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
              if (_qrBase64 != null) ...[
                const SizedBox(height: 16),
                const Text(
                  'QR-код для сканирования на другом устройстве',
                  style: TextStyle(color: Colors.white, fontSize: 12.5),
                ),
                const SizedBox(height: 8),
                Center(
                  child: QrImageView(
                    data: _qrBase64!,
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
                  '«Импорт с другого устройства».',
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

/// QR экспорта содержит Base64, а внешний импорт также принимает JSON.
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
  final token = _bindingValues(data['vk'], 'token').lastOrNull;
  final group =
      _bindingValues(
        data['max'],
        'group',
      ).where(MaxBinding.isGroupId).lastOrNull;
  final api = ref.read(apiClientProvider);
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
