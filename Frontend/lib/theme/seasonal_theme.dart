// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'assets.dart';

enum LaLuneSeason {
  classic('Default', 'Классическая', Icons.auto_awesome_outlined),
  christmas('Christmas', 'Новогодняя', Icons.ac_unit_rounded),
  halloween('Halloween', 'Хэллоуин', Icons.dark_mode_outlined);

  const LaLuneSeason(this.archiveName, this.label, this.icon);
  final String archiveName;
  final String label;
  final IconData icon;

  static LaLuneSeason byArchiveName(String? name) {
    return values.firstWhere(
      (season) => season.archiveName == name,
      orElse: () => classic,
    );
  }
}

const _required = {
  Assets.background,
  Assets.lune,
  Assets.connect,
  Assets.settings,
  Assets.info,
  Assets.logs,
  Assets.maxQr,
  Assets.defaultVpn,
  Assets.trash,
};

class ThemePack {
  const ThemePack(this.directory);
  final Directory directory;

  ImageProvider artwork(String name, {int? cacheWidth}) {
    assert(_required.contains(name));
    return ResizeImage.resizeIfNeeded(
      cacheWidth,
      null,
      FileImage(File('${directory.path}/$name')),
    );
  }

  /// Only built-in archives are supported; no entry may escape the pack root.
  static Future<ThemePack> load(
    LaLuneSeason season, {
    Directory? cacheRoot,
  }) async {
    final cache = cacheRoot ?? await getTemporaryDirectory();
    final directory = Directory(
      '${cache.path}/lalune-themes-v2/${season.archiveName}',
    );
    final data = await rootBundle.load(
      'assets/themes/${season.archiveName}.zip',
    );
    await compute(_unpack, (
      directory.path,
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    ));
    return ThemePack(directory);
  }
}

// Validate the complete manifest before any write. Decompression and disk writes
// take place outside the rendering isolate. Files never come from the network.
Future<void> _unpack((String, Uint8List) args) async {
  final (root, bytes) = args;
  const maxBytes = 24 * 1024 * 1024;
  if (bytes.length > maxBytes) {
    throw const FormatException('Theme pack too large');
  }
  final archive = ZipDecoder().decodeBytes(bytes, verify: true);
  final names = <String>{};
  var total = 0;
  for (final entry in archive) {
    total += entry.size;
    if (!entry.isFile ||
        entry.isSymbolicLink ||
        !_required.contains(entry.name) ||
        !names.add(entry.name) ||
        total > maxBytes) {
      throw const FormatException('Invalid theme pack contents');
    }
  }
  if (names.length != _required.length) {
    throw const FormatException('Incomplete theme pack');
  }
  for (final entry in archive) {
    final file = File('$root/${entry.name}');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(entry.content);
  }
}

class SeasonalTheme extends InheritedWidget {
  const SeasonalTheme({
    super.key,
    required this.season,
    required this.pack,
    required this.changing,
    required this.onSelect,
    this.drifts = true,
    this.onDrifts,
    required super.child,
  });

  final LaLuneSeason season;
  final ThemePack? pack;
  final bool drifts;
  final ValueChanged<bool>? onDrifts;
  final bool changing;
  final Future<bool> Function(LaLuneSeason) onSelect;

  static SeasonalTheme? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SeasonalTheme>();

  @override
  bool updateShouldNotify(SeasonalTheme oldWidget) =>
      season != oldWidget.season ||
      pack != oldWidget.pack ||
      drifts != oldWidget.drifts ||
      changing != oldWidget.changing;
}

class ThemedImage extends StatelessWidget {
  const ThemedImage(
    this.name, {
    super.key,
    this.width,
    this.height,
    this.cacheWidth,
    this.fit,
    this.filterQuality = FilterQuality.medium,
    this.errorBuilder,
  });

  final String name;
  final double? width, height;
  final int? cacheWidth;
  final BoxFit? fit;
  final FilterQuality filterQuality;
  final ImageErrorWidgetBuilder? errorBuilder;

  @override
  Widget build(BuildContext context) {
    final pack = SeasonalTheme.maybeOf(context)?.pack;
    if (pack == null) {
      return errorBuilder?.call(
            context,
            StateError('Theme artwork unavailable'),
            null,
          ) ??
          SizedBox(width: width, height: height);
    }
    return Image(
      image: pack.artwork(name, cacheWidth: cacheWidth),
      width: width,
      height: height,
      fit: fit,
      filterQuality: filterQuality,
      errorBuilder: errorBuilder,
    );
  }
}
