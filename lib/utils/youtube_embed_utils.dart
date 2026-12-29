import 'video_embed_document.dart';

class YouTubeEmbedInfo {
  const YouTubeEmbedInfo._(this.videoId);

  static const clientBaseUrl = videoEmbedClientBaseUrl;

  final String videoId;

  Uri get thumbnailUri =>
      Uri.https('i.ytimg.com', '/vi/$videoId/hqdefault.jpg');

  Uri get embedUri => Uri.https(
    'www.youtube-nocookie.com',
    '/embed/$videoId',
    const {'autoplay': '1', 'playsinline': '1', 'rel': '0', 'enablejsapi': '1'},
  );

  String get embedDocument =>
      buildVideoEmbedDocument(embedUri, title: 'YouTube video player');

  static YouTubeEmbedInfo? tryParse(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) return null;
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null) return null;

    final host = uri.host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');
    final segments = uri.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList();
    String? videoId;

    if (host == 'youtu.be') {
      videoId = segments.firstOrNull;
    } else if (host == 'youtube.com' || host == 'youtube-nocookie.com') {
      if (segments.length >= 2 &&
          const {'embed', 'shorts', 'live'}.contains(segments.first)) {
        videoId = segments[1];
      } else {
        videoId = uri.queryParameters['v'];
      }
    }

    if (videoId == null || !RegExp(r'^[A-Za-z0-9_-]{6,}$').hasMatch(videoId)) {
      return null;
    }
    return YouTubeEmbedInfo._(videoId);
  }
}
