// SPDX-License-Identifier: Apache-2.0

class ReleaseAsset {
  const ReleaseAsset({
    required this.name,
    required this.url,
    required this.size,
    required this.sha256,
  });

  final String name;
  final Uri url;
  final int size;
  final String sha256;
}

class UpdateInfo {
  const UpdateInfo({
    required this.tag,
    required this.name,
    required this.changelog,
    required this.url,
    required this.publishedAt,
    this.assets = const {},
  });

  final String tag;
  final String name;
  final String changelog;
  final Uri url;
  final DateTime publishedAt;
  final Map<String, ReleaseAsset> assets;
}
