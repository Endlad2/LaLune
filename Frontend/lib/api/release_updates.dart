// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/update_info.dart';

// Official builds stamp the exact tag, including the git suffix on CI builds.
const installedRelease = String.fromEnvironment(
  'LALUNE_RELEASE_TAG',
  defaultValue: 'dev',
);

class ReleaseUpdates {
  ReleaseUpdates(this.client, {this.installedTag = installedRelease});

  final http.Client client;
  final String installedTag;

  static final _tagPattern = RegExp(
    r'^v?(\d{1,9})\.(\d{1,9})(?:\.(\d{1,9}))?(?:-([0-9a-f]{7,40}))?$',
    caseSensitive: false,
  );
  static const _repo = '/repos/Endlad2/LaLune/releases';
  static String _canonical(String version) =>
      version.trim().toLowerCase().replaceFirst(RegExp(r'^v'), '');

  Future<Map<String, dynamic>?> _release(String path) async {
    final response = await client
        .get(
          Uri.https('api.github.com', '$_repo/$path'),
          headers: {'Accept': 'application/vnd.github+json'},
        )
        .timeout(const Duration(seconds: 8));
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw StateError('GitHub Releases: HTTP ${response.statusCode}');
    }
    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  /// Published tags like 1.0.1-7fb0953 use a git SHA, not a SemVer
  /// prerelease identifier. Never compare the SHA lexically.
  Future<({String latestTag, UpdateInfo? update})> check() async {
    final latest = await _release('latest');
    if (latest == null) return (latestTag: '', update: null);
    final tag = latest['tag_name'] as String? ?? '';
    final published = DateTime.tryParse(
      latest['published_at'] as String? ?? '',
    );
    final remote = _tagPattern.firstMatch(tag);
    if (remote == null ||
        published == null ||
        latest['draft'] == true ||
        latest['prerelease'] == true) {
      throw const FormatException('Invalid GitHub release');
    }

    final local = _tagPattern.firstMatch(installedTag);
    if (local == null || _canonical(tag) == _canonical(installedTag)) {
      return (latestTag: tag, update: null);
    }

    var comparison = 0;
    for (var i = 1; i <= 3; i++) {
      comparison = int.parse(
        remote[i] ?? '0',
      ).compareTo(int.parse(local[i] ?? '0'));
      if (comparison != 0) break;
    }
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
        url: Uri.https('github.com', '/Endlad2/LaLune/releases/tag/$tag'),
        publishedAt: published,
      ),
    );
  }
}
