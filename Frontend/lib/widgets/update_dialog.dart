// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/release_install.dart';
import '../models/update_info.dart';
import 'glass_dialog.dart';
import 'point_dialog.dart';

Future<void> showReleaseUpdate(
  BuildContext context,
  UpdateInfo update, {
  Future<bool> Function(Uri)? openRelease,
  bool startInstallation = false,
}) async {
  ReleaseAsset? asset;
  try {
    asset = await ReleaseInstall.select(update);
  } catch (_) {
    // Keep the release accessible if the local package format cannot be read.
  }
  if (!context.mounted) return;
  await showPointDialog<void>(
    context: context,
    barrierDismissible: false,
    builder:
        (_) => _UpdateDialog(
          update: update,
          asset: asset,
          openRelease: openRelease,
          startInstallation: startInstallation,
        ),
  );
}

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({
    required this.update,
    required this.asset,
    required this.openRelease,
    required this.startInstallation,
  });

  final UpdateInfo update;
  final ReleaseAsset? asset;
  final Future<bool> Function(Uri)? openRelease;
  final bool startInstallation;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  bool _busy = false;
  String? _status;
  String? _error;
  double? _progress;

  @override
  void initState() {
    super.initState();
    if (widget.startInstallation && widget.asset != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _install();
      });
    }
  }

  Future<void> _install() async {
    if (_busy) return;
    final asset = widget.asset;
    if (asset == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _status = 'Подготовка к скачиванию';
      _progress = null;
    });
    try {
      await ReleaseInstall.install(asset, widget.update.assets, (
        status,
        progress,
      ) {
        if (!mounted) return;
        setState(() {
          _status = status;
          _progress = progress;
        });
      });
      if (mounted) {
        setState(
          () => _status = 'Подтвердите обновление в установщике Android.',
        );
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _status = null;
          _error = switch (error) {
            FormatException(:final message) => message,
            StateError(:final message) => message,
            PlatformException(:final message) => message ?? 'Ошибка установки',
            FileSystemException() =>
              'Не удалось записать файлы обновления. Проверьте права доступа и свободное место.',
            _ =>
              'Не удалось скачать обновление. Проверьте соединение и повторите попытку.',
          };
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open() async {
    final url = widget.update.url;
    try {
      final opened =
          await (widget.openRelease?.call(url) ??
              launchUrl(url, mode: LaunchMode.externalApplication));
      if (opened) {
        if (mounted) Navigator.pop(context);
        return;
      }
    } catch (_) {
      // Copy the release link when no browser is available.
    }
    await Clipboard.setData(ClipboardData(text: url.toString()));
    if (mounted) setState(() => _status = 'Ссылка на релиз скопирована');
  }

  @override
  Widget build(BuildContext context) {
    final update = widget.update;
    final notes =
        update.changelog
            .split('\n')
            .where((line) => !line.toLowerCase().contains('full changelog'))
            .join('\n')
            .replaceAllMapped(
              RegExp(r'\[([^\]]+)\]\(https?://[^)]+\)'),
              (m) => m[1]!,
            )
            .replaceAll(RegExp(r'^#{1,6}\s+', multiLine: true), '')
            .replaceAll('**', '')
            .trim();
    final supported = widget.asset != null;
    final colors = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !_busy,
      child: GlassAlertDialog(
        scrollable: true,
        title: const Text('Доступно обновление LaLune'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              update.tag,
              style: TextStyle(
                color: colors.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (notes.isNotEmpty) ...[
              const SizedBox(height: 16),
              const Text(
                'Что нового',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Text(notes),
            ],
            if (!supported) ...[
              const SizedBox(height: 12),
              Text(
                Platform.isIOS
                    ? 'IPA из GitHub устанавливается через сайдлоадер.'
                    : 'Для этой системы пока нет пакета автообновления.',
              ),
            ],
            if (_status != null) ...[
              const SizedBox(height: 12),
              Text(_status!),
            ],
            if (_busy) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: _progress),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(_error!, style: TextStyle(color: colors.error)),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Закрыть'),
          ),
          FilledButton.icon(
            onPressed: _busy ? null : (supported ? _install : _open),
            icon: Icon(supported ? Icons.system_update_alt : Icons.open_in_new),
            label: Text(
              supported
                  ? (_error == null ? 'Обновить' : 'Повторить')
                  : 'Открыть релиз',
            ),
          ),
        ],
      ),
    );
  }
}
