// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/update_info.dart';

// Official builds stamp the exact tag, including the git suffix on CI builds.
const installedRelease = String.fromEnvironment(
  'LALUNE_RELEASE_TAG',
  defaultValue: 'dev',
);
const releaseRepository = String.fromEnvironment(
  'LALUNE_RELEASE_REPOSITORY',
  defaultValue: 'Endlad2/LaLune',
);
const previewUpdates = bool.fromEnvironment('LALUNE_PREVIEW_UPDATES');

class ReleaseUpdates {
  ReleaseUpdates(
    this.client, {
    this.installedTag = installedRelease,
    this.includePreviews = previewUpdates,
    this.acceptAssets,
    String? platform,
  }) : _platformOverride = platform;

  final http.Client client;
  final String installedTag;
  final bool includePreviews;
  final bool Function(Map<String, ReleaseAsset>)? acceptAssets;
  final String? _platformOverride;

  static String get _currentPlatform {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return '';
  }

  String get _platform => _platformOverride ?? _currentPlatform;

  static final _platformLabel = RegExp(
    r'^(?:платформы|измен[её]нные\s+платформы|затронутые\s+платформы|platforms|changed\s+platforms)\s*:\s*(.*)$',
    caseSensitive: false,
  );

  static const _allPlatforms = {
    'android',
    'ios',
    'windows',
    'linux',
    'macos',
  };

  /// A release may declare the platforms it changed:
  /// `Платформы: Android, iOS`. Older releases without the line stay visible
  /// everywhere. Returns null when the line is absent.
  static Set<String>? _releasePlatforms(String body) {
    for (final sourceLine in body.split('\n')) {
      final line = sourceLine
          .trim()
          .replaceAll(RegExp(r'^[#>*•\-\s]+'), '')
          .replaceAll('**', '')
          .replaceAll('__', '')
          .trim();
      final match = _platformLabel.firstMatch(line);
      if (match == null) continue;
      final raw = (match.group(1) ?? '').trim();
      if (raw.isEmpty) return {};
      final result = <String>{};
      for (final part in raw.split(RegExp(r'[,;|/+]|\s+'))) {
        final token = part
            .toLowerCase()
            .replaceAll(RegExp(r'[`*_"«»]'), '')
            .trim();
        if (token.isEmpty) continue;
        if (token == 'all' ||
            token == 'все' ||
            token == 'всё' ||
            token == 'all platforms') {
          result.addAll(_allPlatforms);
        } else if (token == 'android' || token == 'андроид') {
          result.add('android');
        } else if (token == 'ios' ||
            token == 'иос' ||
            token == 'iphone' ||
            token == 'ipad') {
          result.add('ios');
        } else if (token == 'windows' || token == 'виндовс' || token == 'win') {
          result.add('windows');
        } else if (token == 'linux' || token == 'линукс') {
          result.add('linux');
        } else if (token == 'macos' ||
            token == 'mac' ||
            token == 'osx' ||
            token == 'macosx') {
          result.add('macos');
        }
      }
      return result;
    }
    return null;
  }

  bool _matchesPlatform(Map<String, dynamic> release) {
    final platforms = _releasePlatforms(
      (release['body'] as String?) ?? '',
    );
    if (platforms == null) return true;
    if (platforms.isEmpty) return false;
    final platform = _platform;
    return platform.isNotEmpty && platforms.contains(platform);
  }

  bool _accepts(Map<String, dynamic> release, String tag) =>
      (acceptAssets?.call(_assets(release, tag)) ?? true) &&
      _matchesPlatform(release);

  static final _tagPattern = RegExp(
    r'^v?(\d{1,9})\.(\d{1,9})(?:\.(\d{1,9}))?(?:-([0-9a-f]{7,40}))?$',
    caseSensitive: false,
  );
  static const _repo = '/repos/$releaseRepository/releases';
  static String _canonical(String version) =>
      version.trim().toLowerCase().replaceFirst(RegExp(r'^v'), '');

  Future<Object?> _getReleaseData(String path) async {
    final response = await client
        .get(
          Uri.https(
            'api.github.com',
            path.isEmpty ? _repo : '$_repo/$path',
            path.isEmpty ? {'per_page': '100'} : null,
          ),
          headers: {'Accept': 'application/vnd.github+json'},
        )
        .timeout(const Duration(seconds: 8));
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw StateError('GitHub Releases: HTTP ${response.statusCode}');
    }
    return jsonDecode(utf8.decode(response.bodyBytes));
  }

  Future<Map<String, dynamic>?> _release(String path) async =>
      await _getReleaseData(path) as Map<String, dynamic>?;

  Future<Map<String, dynamic>?> _latest() async {
    if (!includePreviews) {
      final stable = await _release('latest');
      final tag = stable?['tag_name'];
      if (stable != null && tag is String && _accepts(stable, tag)) {
        return stable;
      }
    }
    final releases = await _getReleaseData('') as List<dynamic>? ?? [];
    final previews =
        releases.whereType<Map<String, dynamic>>().where((entry) {
          final tag = entry['tag_name'];
          return entry['draft'] == false &&
              (includePreviews || entry['prerelease'] == false) &&
              tag is String &&
              _tagPattern.hasMatch(tag) &&
              DateTime.tryParse(entry['published_at'] as String? ?? '') !=
                  null &&
              (acceptAssets?.call(_assets(entry, tag)) ?? true) &&
              _matchesPlatform(entry);
        }).toList();
    previews.sort((a, b) {
      final version = _compareVersions(
        _tagPattern.firstMatch(b['tag_name'] as String)!,
        _tagPattern.firstMatch(a['tag_name'] as String)!,
      );
      return version != 0
          ? version
          : DateTime.parse(
            b['published_at'] as String,
          ).compareTo(DateTime.parse(a['published_at'] as String));
    });
    return previews.isEmpty ? null : previews.first;
  }

  static int _compareVersions(RegExpMatch a, RegExpMatch b) {
    for (var i = 1; i <= 3; i++) {
      final result = int.parse(a[i] ?? '0').compareTo(int.parse(b[i] ?? '0'));
      if (result != 0) return result;
    }
    return 0;
  }

  Map<String, ReleaseAsset> _assets(Map<String, dynamic> release, String tag) {
    final result = <String, ReleaseAsset>{};
    for (final item in release['assets'] as List<dynamic>? ?? []) {
      if (item is! Map<String, dynamic>) continue;
      final name = item['name'];
      final digest = item['digest'];
      final size = item['size'];
      if (name is! String ||
          !RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]+$').hasMatch(name) ||
          digest is! String ||
          !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest) ||
          size is! int ||
          size <= 0 ||
          item['state'] != 'uploaded') {
        continue;
      }
      result[name] = ReleaseAsset(
        name: name,
        url: Uri.https(
          'github.com',
          '/$releaseRepository/releases/download/$tag/$name',
        ),
        size: size,
        sha256: digest.substring(7),
      );
    }
    return Map.unmodifiable(result);
  }

  /// Published tags like 1.0.1-7fb0953 use a git SHA, not a SemVer
  /// prerelease identifier. Never compare the SHA lexically.
  Future<({String latestTag, UpdateInfo? update})> check() async {
    final latest = await _latest();
    if (latest == null) return (latestTag: '', update: null);
    final tag = latest['tag_name'] as String? ?? '';
    final published = DateTime.tryParse(
      latest['published_at'] as String? ?? '',
    );
    final remote = _tagPattern.firstMatch(tag);
    if (remote == null ||
        published == null ||
        latest['draft'] == true ||
        (!includePreviews && latest['prerelease'] == true)) {
      throw const FormatException('Invalid GitHub release');
    }

    final local = _tagPattern.firstMatch(installedTag);
    if (local == null || _canonical(tag) == _canonical(installedTag)) {
      return (latestTag: tag, update: null);
    }

    final comparison = _compareVersions(remote, local);
    if (comparison == 0) {
      // The exact installed build can legitimately be newer than /latest.
      // Compare publication times for same-base releases, not their hashes.
      final previous = await _release('tags/$installedTag');
      final installedAt = DateTime.tryParse(
        previous?['published_at'] as String? ?? '',
      );
      if (installedAt == null || !published.isAfter(installedAt)) {
        return (latestTag: tag, update: null);
      }
    } else if (comparison < 0) {
      return (latestTag: tag, update: null);
    }

    final name = (latest['name'] as String? ?? '').trim();
    return (
      latestTag: tag,
      update: UpdateInfo(
        tag: tag,
        name: name.isEmpty ? tag : name,
        changelog: (latest['body'] as String? ?? '').trim(),
        // Construct the exact project link instead of trusting arbitrary
        // links in a remote changelog.
        url: Uri.https('github.com', '/$releaseRepository/releases/tag/$tag'),
        publishedAt: published,
        assets: _assets(latest, tag),
      ),
    );
  }
}
