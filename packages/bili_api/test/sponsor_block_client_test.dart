import 'dart:convert';
import 'dart:typed_data';

import 'package:bili_api/bili_api.dart';
import 'package:test/test.dart';

void main() {
  test(
    'read request has cid, one encoded categories array and no credentials',
    () async {
      final transport = _Transport(200, [_row()]);
      final result = await SponsorBlockClient(
        transport,
      ).segments('BV123', '42', categories: ['sponsor']);
      expect(result.single.start, const Duration(seconds: 10));
      expect(transport.uri?.origin, 'https://bsb.prts.cc');
      expect(transport.uri?.path, '/api/skipSegments');
      expect(transport.uri?.queryParameters['categories'], '["sponsor"]');
      expect(transport.uri?.queryParameters['cid'], '42');
      expect(
        transport.headers.keys.map((key) => key.toLowerCase()),
        isNot(contains('cookie')),
      );
      expect(transport.timeout, const Duration(seconds: 8));
    },
  );
  test(
    'custom server keeps its scheme, port and encoded path prefix',
    () async {
      final transport = _Transport(200, [_row()]);
      final segments = await SponsorBlockClient(transport).segments(
        'BV123',
        '42',
        categories: ['sponsor'],
        serverUrl: Uri.parse('http://[::1]:8000/sponsor%20block/'),
      );
      expect(segments, hasLength(1));
      final uri = transport.uri!;
      expect(uri.toString(), startsWith('http://[::1]:8000/sponsor%20block/'));
      expect(uri.pathSegments, ['sponsor block', 'api', 'skipSegments']);
      expect(uri.queryParameters, {
        'videoID': 'BV123',
        'cid': '42',
        'categories': '["sponsor"]',
      });
      expect(
        transport.headers.keys.map((key) => key.toLowerCase()),
        isNot(anyElement(isIn(['cookie', 'authorization']))),
      );
    },
  );
  test(
    '404 is empty, and invalid cid/action/range/category are discarded',
    () async {
      expect(
        await SponsorBlockClient(
          _Transport(404, []),
        ).segments('BV123', '42', categories: ['sponsor']),
        isEmpty,
      );
      final rows = [
        _row(),
        _row()..['cid'] = '43',
        _row()..['actionType'] = 'mute',
        _row()..['segment'] = [20, 10],
        _row()..['category'] = 'intro',
        _row()..['videoDuration'] = 1e308,
      ];
      expect(
        await SponsorBlockClient(
          _Transport(200, rows),
        ).segments('BV123', '42', categories: ['sponsor']),
        hasLength(1),
      );
    },
  );
  test('default nodes fall back to the next mirror on failure', () async {
    final transport = _NodeTransport({
      'bsb.prts.cc': () => throw const ApiFailure(
        ApiFailureCategory.network,
        'sponsor.segments',
      ),
      'bsb.mugendaimewtype.com': () => ApiHttpResponse(
        200,
        Uint8List.fromList(utf8.encode(jsonEncode([_row()]))),
        const {},
      ),
    });
    final segments = await SponsorBlockClient(
      transport,
    ).segments('BV123', '42', categories: ['sponsor']);
    expect(segments, hasLength(1));
    expect(transport.hosts, ['bsb.prts.cc', 'bsb.mugendaimewtype.com']);
  });
  test('every default node failing surfaces one classified failure', () async {
    final transport = _NodeTransport({
      for (final node in SponsorBlockClient.defaultServers)
        node.host: () => throw const ApiFailure(
          ApiFailureCategory.network,
          'sponsor.segments',
        ),
    });
    await expectLater(
      SponsorBlockClient(
        transport,
      ).segments('BV123', '42', categories: ['sponsor']),
      throwsA(
        isA<ApiFailure>().having(
          (error) => error.category,
          'category',
          ApiFailureCategory.network,
        ),
      ),
    );
    expect(
      transport.hosts,
      SponsorBlockClient.defaultServers.map((node) => node.host).toList(),
    );
  });
  test('an exhausted total budget tries no further nodes', () async {
    final transport = _NodeTransport({});
    await expectLater(
      SponsorBlockClient(transport).segments(
        'BV123',
        '42',
        categories: ['sponsor'],
        totalTimeout: Duration.zero,
      ),
      throwsA(isA<ApiFailure>()),
    );
    expect(transport.hosts, isEmpty);
  });
  test('an explicit server is never replaced by the default nodes', () async {
    final transport = _NodeTransport({
      'resolver.example.com': () => throw const ApiFailure(
        ApiFailureCategory.network,
        'sponsor.segments',
      ),
    });
    await expectLater(
      SponsorBlockClient(transport).segments(
        'BV123',
        '42',
        categories: ['sponsor'],
        serverUrl: Uri.parse('https://resolver.example.com'),
      ),
      throwsA(isA<ApiFailure>()),
    );
    expect(transport.hosts, ['resolver.example.com']);
  });
  test(
    'cancellation and bounded malformed payload remain classified failures',
    () async {
      final token = ApiCancellation()..cancel();
      await expectLater(
        SponsorBlockClient(
          _Transport(200, []),
        ).segments('BV123', '42', categories: ['sponsor'], cancellation: token),
        throwsA(
          isA<ApiFailure>().having(
            (e) => e.category,
            'category',
            ApiFailureCategory.cancelled,
          ),
        ),
      );
      await expectLater(
        SponsorBlockClient(
          _Transport(200, List.generate(513, (_) => _row())),
        ).segments('BV123', '42', categories: ['sponsor']),
        throwsA(
          isA<ApiFailure>().having(
            (e) => e.category,
            'category',
            ApiFailureCategory.protocol,
          ),
        ),
      );
    },
  );
}

Map<String, Object?> _row() => {
  'segment': [10, 20],
  'cid': '42',
  'UUID': 'uuid',
  'category': 'sponsor',
  'actionType': 'skip',
  'videoDuration': 120,
};

final class _NodeTransport implements ApiTransport {
  _NodeTransport(this.replies);
  final Map<String, ApiHttpResponse Function()> replies;
  final hosts = <String>[];

  @override
  Future<ApiHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    required Duration timeout,
    ApiCancellation? cancellation,
  }) async {
    hosts.add(uri.host);
    final reply = replies[uri.host];
    if (reply == null) {
      throw StateError('unexpected host ${uri.host}');
    }
    return reply();
  }
}

final class _Transport implements ApiTransport {
  _Transport(this.status, this.payload);
  final int status;
  final Object payload;
  Uri? uri;
  Map<String, String> headers = {};
  Duration? timeout;
  @override
  Future<ApiHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    required Duration timeout,
    ApiCancellation? cancellation,
  }) async {
    this.uri = uri;
    this.headers = headers;
    this.timeout = timeout;
    return ApiHttpResponse(
      status,
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
      const {},
    );
  }
}
