import 'dart:convert';
import 'dart:typed_data';

import '../models.dart';
import '../transport.dart';

/// Read-only BilibiliSponsorBlock API, isolated from Bilibili credentials.
///
/// The community-maintained nodes come from the revival project's official
/// list (`nkbe.top/bilisponsorblock/servers.v4.json`). Nodes rotate, so the
/// default is an ordered set: the first reachable node answers, and an
/// explicit user server always wins over the built-in list.
final class SponsorBlockClient {
  SponsorBlockClient(this.transport);
  final ApiTransport transport;

  /// Official nodes in preference order (primary, then public mirrors).
  static final defaultServers = List<Uri>.unmodifiable([
    Uri.parse('https://bsb.prts.cc'),
    Uri.parse('https://bsb.mugendaimewtype.com'),
    Uri.parse('https://bsb.nkbe.top'),
  ]);

  /// Per-node request budget.
  static const requestTimeout = Duration(seconds: 8);

  /// Overall budget across the fallback chain, so three hanging nodes cannot
  /// delay an optional skip lookup for the full 24 seconds.
  static const defaultTotalTimeout = Duration(seconds: 15);

  Future<List<ApiSponsorSegment>> segments(
    String bvid,
    String cid, {
    required List<String> categories,
    Uri? serverUrl,
    ApiCancellation? cancellation,
    Duration totalTimeout = defaultTotalTimeout,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      throw const ApiFailure(ApiFailureCategory.cancelled, 'sponsor.segments');
    }
    if (categories.isEmpty) return const [];
    final servers = serverUrl != null ? <Uri>[serverUrl] : defaultServers;
    ApiFailure? lastFailure;
    final watch = Stopwatch()..start();
    for (final server in servers) {
      if (cancellation?.isCancelled ?? false) {
        throw const ApiFailure(
          ApiFailureCategory.cancelled,
          'sponsor.segments',
        );
      }
      final remaining = totalTimeout - watch.elapsed;
      if (remaining <= Duration.zero) break;
      final timeout = remaining < requestTimeout ? remaining : requestTimeout;
      try {
        final request = _request(server, bvid, cid, categories);
        final body = await _fetchBody(request, cancellation, timeout: timeout);
        if (body == null) return const [];
        return _parse(body, cid, categories);
      } on ApiFailure catch (error) {
        if (error.category == ApiFailureCategory.cancelled) rethrow;
        lastFailure = error;
      }
    }
    throw lastFailure ??
        const ApiFailure(ApiFailureCategory.network, 'sponsor.segments');
  }

  static Uri _request(
    Uri server,
    String bvid,
    String cid,
    List<String> categories,
  ) {
    final pathPrefix = server.path.replaceFirst(RegExp(r'/+$'), '');
    return server.replace(
      path: '$pathPrefix/api/skipSegments',
      queryParameters: {
        'videoID': bvid,
        'cid': cid,
        'categories': jsonEncode(categories.take(16).toList()),
      },
    );
  }

  /// Returns the decoded body, or null when the node has no data (404).
  Future<Uint8List?> _fetchBody(
    Uri request,
    ApiCancellation? cancellation, {
    required Duration timeout,
  }) async {
    final response = await transport.get(
      request,
      headers: const {'origin': 'bilisail', 'x-ext-version': '0.1.0'},
      timeout: timeout,
      cancellation: cancellation,
    );
    if (cancellation?.isCancelled ?? false) {
      throw const ApiFailure(ApiFailureCategory.cancelled, 'sponsor.segments');
    }
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw ApiFailure(
        ApiFailureCategory.http,
        'sponsor.segments',
        httpStatus: response.statusCode,
      );
    }
    if (response.body.length > 512 * 1024) {
      throw const ApiFailure(ApiFailureCategory.protocol, 'sponsor.segments');
    }
    return response.body;
  }

  static List<ApiSponsorSegment> _parse(
    Uint8List body,
    String cid,
    List<String> categories,
  ) {
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! List || decoded.length > 512) {
        throw const FormatException('segment capacity');
      }
      final result = <ApiSponsorSegment>[];
      final ids = <String>{};
      for (final row in decoded) {
        if (row is! Map<String, Object?>) continue;
        final range = row['segment'];
        final id = row['UUID'];
        final category = row['category'];
        final duration = row['videoDuration'];
        if (row['cid']?.toString() != cid ||
            row['actionType'] != 'skip' ||
            id is! String ||
            id.isEmpty ||
            id.length > 128 ||
            category is! String ||
            !categories.contains(category) ||
            duration is! num ||
            !duration.isFinite ||
            duration < 0 ||
            duration > 7 * 24 * 3600 ||
            range is! List ||
            range.length != 2) {
          continue;
        }
        final start = range[0];
        final end = range[1];
        if (start is! num ||
            end is! num ||
            !start.isFinite ||
            !end.isFinite ||
            start < 0 ||
            end <= start ||
            end > 7 * 24 * 3600 ||
            !ids.add(id)) {
          continue;
        }
        result.add(
          ApiSponsorSegment(
            id: id,
            category: category,
            start: Duration(microseconds: (start * 1000000).round()),
            end: Duration(microseconds: (end * 1000000).round()),
            videoDuration: Duration(microseconds: (duration * 1000000).round()),
          ),
        );
      }
      result.sort((a, b) => a.start.compareTo(b.start));
      return List.unmodifiable(result);
    } on FormatException {
      throw const ApiFailure(ApiFailureCategory.protocol, 'sponsor.segments');
    }
  }
}

final class ApiSponsorSegment {
  const ApiSponsorSegment({
    required this.id,
    required this.category,
    required this.start,
    required this.end,
    required this.videoDuration,
  });
  final String id;
  final String category;
  final Duration start;
  final Duration end;
  final Duration videoDuration;
}
