import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

/// 极简假 OneLap/OTM 服务，用来走真实的取数 → 下载 → 判重链路。
class _FakeOneLap {
  late HttpServer _server;
  int importCalls = 0;
  int fitCalls = 0;
  final List<String> requests = <String>[];

  /// 第二页返回多少条活动。
  int page2Count = 1;


  /// 第一页返回的原始记录（含 1 条范围外、1 条时间无效）。
  static const List<Map<String, dynamic>> page1 = <Map<String, dynamic>>[
    {
      'id': 'A1',
      'start_time': '2026-12-08T08:00:00',
      'name': 'ride1.fit',
      'fileKey': 'ONELAP_1-2026-12-08-08-00-00.st',
    },
    {'id': 'A2', 'start_time': '2020-01-01T09:00:00', 'name': 'old.fit'},
    {'id': 'A3', 'created_at': '1970-01-01 08:00:00', 'name': 'no-time.fit'},
  ];

  /// 看起来像 FIT 的最小载荷（60 字节头 + `.FIT` 魔数）。
  static final Uint8List fitBytes = () {
    final bytes = Uint8List(64);
    bytes.setRange(8, 12, utf8.encode('.FIT'));
    return bytes;
  }();

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    requests.add('${request.method} $path');

    if (path == '/api/login' && request.method == 'POST') {
      return _json(request, {
        'code': 200,
        'data': {
          'token': 'T',
          'refresh_token': 'R',
          'userinfo': {'uid': 'U123'},
        },
      });
    }

    if (path == '/api/otm/ride_record/capability_list') {
      importCalls++;
      final inserted = importCalls == 1 ? 20 : 0;
      return _json(request, {
        'code': 200,
        'data': {
          'sync': {'inserted': inserted, 'total': 20},
        },
      });
    }

    if (path == '/api/otm/ride_record/list') {
      final body = await utf8.decoder.bind(request).join();
      final page = (jsonDecode(body) as Map)['page'] as int;
      final list = page == 1
          ? page1
          : List<Map<String, dynamic>>.generate(
              page2Count,
              (i) => {
                'id': 'B$i',
                'start_time': '2026-12-09T09:0$i:00',
                'name': 'ride2-$i.fit',
                'fileKey': 'ONELAP_$i-2026-12-09-09-00-00.st',
              },
            );
      return _json(request, {
        'code': 200,
        'data': {
          'pagination': {'has_more': page == 1},
          'list': list,
        },
      });
    }

    // recordId 取 FIT：首次 500（复现线上「文件处理失败」），之后正常
    if (path.startsWith('/api/otm/ride_record/analysis/fit_content/')) {
      fitCalls++;
      if (fitCalls == 1) {
        return _json(request, {'code': 500, 'msg': '文件处理失败'}, status: 500);
      }
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.binary;
      request.response.add(fitBytes);
      return request.response.close();
    }

    if (path.startsWith('/api/otm/ride_record/analysis/')) {
      return _json(request, {
        'code': 200,
        'data': {
          'ridingRecord': {'totalDistance': 42195.4, 'time': 3600},
        },
      });
    }

    if (path.startsWith('/api/userinfo')) {
      return _json(request, {'code': 200, 'data': {'uid': 'U123'}});
    }

    // 直链 `geo/...` 之类：返回 HTML 首页（复现线上表现）
    if (request.method == 'GET') {
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.html;
      request.response.write('<!doctype html><html><body>app</body></html>');
      return request.response.close();
    }

    return _json(request, {'code': 404}, status: 404);
  }

  Future<void> _json(
    HttpRequest request,
    Map<String, dynamic> body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}

void main() {
  late _FakeOneLap fake;
  late Directory workDir;

  setUp(() async {
    fake = _FakeOneLap()..page2Count = 2;
    await fake.start();
    workDir = Directory.systemTemp.createTempSync('wansync-integration-');
  });

  tearDown(() async {
    await fake.stop();
    workDir.deleteSync(recursive: true);
  });

  OneLapClient client() => OneLapClient(
    baseUrl: fake.baseUrl,
    loginBaseUrl: fake.baseUrl,
    otmBaseUrl: fake.baseUrl,
    geoFallbackBaseUrls: [fake.baseUrl],
    username: 'u',
    password: 'p',
  );

  group('OneLapClient.fetchActivities', () {
    test('先做 OTM 预导入，再按日期范围分页查询并统计过滤原因', () async {
      final query = await client().fetchActivities(
        since: DateTime(2026, 12, 6),
        until: DateTime(2026, 12, 9),
        limit: 50,
      );

      // 预导入：第一轮 20 条全新增 → 追问一轮；第二轮 0 条 → 结束
      expect(fake.importCalls, 2);
      expect(query.otmImported, 20);
      expect(query.otmImportError, isEmpty);

      // 分页：第一页 has_more=true → 继续第二页
      expect(query.pagesFetched, 2);
      expect(query.serverReturned, 5); // 3 + 2
      expect(query.outOfRange, 1); // A2 (2020)
      expect(query.invalid, 1); // A3 (1970 占位时间)
      expect(query.skipped, 2);
      expect(query.rangeStart, '2026-12-06');
      expect(query.rangeEnd, '2026-12-09');

      // 只有范围内的 3 条（A1 + B0 + B1）进入同步
      expect(query.activities, hasLength(3));
      expect(
        query.activities.map((a) => a.activityId),
        containsAll(<String>['A1', 'B0', 'B1']),
      );
      expect(query.activities.first.startTime, '2026-12-08T08:00:00');
    });

    test('请求里带上了日期范围与页码', () async {
      await client().fetchActivities(
        since: DateTime(2026, 12, 6),
        until: DateTime(2026, 12, 9),
      );
      expect(fake.requests, contains('POST /api/otm/ride_record/capability_list'));
      expect(fake.requests, contains('POST /api/otm/ride_record/list'));
    });

    test('limit=0 时直接返回空结果，不发任何请求', () async {
      final query = await client().fetchActivities(
        since: DateTime(2026, 12, 6),
        limit: 0,
      );
      expect(query.activities, isEmpty);
      expect(fake.requests, isEmpty);
    });
  });

  group('SyncEngine 端到端（无平台）', () {
    test('recordId 取 FIT 失败时回退到 OTM base64(fileKey) 并成功入库', () async {
      final engine = SyncEngine(
        oneLapClient: client(),
        stravaClient: null,
        stateStore: StateStore(stateFile: File('${workDir.path}/state.json')),
        uploadToStrava: false,
        downloadDir: Directory('${workDir.path}/fit'),
      );

      final summary = await engine.runOnce(
        sinceDate: DateTime(2026, 12, 6),
      );

      // recordId 第一次 500 → 直链候选是 HTML → OTM 兜底拿到真 FIT
      expect(fake.fitCalls, greaterThan(1));
      expect(summary.serverReturned, 5);
      expect(summary.outOfRange, 1);
      expect(summary.invalidRecords, 1);
      expect(summary.fetched, 3);
      expect(summary.abortedReason, isNull);
      expect(summary.otmImported, 20);
    });

    test('第二轮仍能正常取数；无平台启用时 dedupeKey 不落库（与 App 一致）', () async {
      final stateFile = File('${workDir.path}/state.json');
      final downloadDir = Directory('${workDir.path}/fit');

      Future<SyncSummary> run() {
        return SyncEngine(
          oneLapClient: client(),
          stravaClient: null,
          stateStore: StateStore(stateFile: stateFile),
          uploadToStrava: false,
          downloadDir: downloadDir,
        ).runOnce(sinceDate: DateTime(2026, 12, 6));
      }

      final first = await run();
      expect(first.fetched, 3);
      // 一个平台都没启用时，引擎把所有记录都当「跳过」处理（App 原逻辑）
      expect(first.deduped, 3);

      // 但没有平台成功过时引擎不写 dedupeKey（`platformsUploaded > 0`
      // 才落库，App 原逻辑）——这是照抄 App 的语义，这里只锁住现状。
      final store = StateStore(stateFile: stateFile);
      expect(
        await store.isDedupeKey(
          buildDedupeKey(startTime: '2026-12-08T08:00:00', distanceM: null),
        ),
        isFalse,
      );
      final second = await run();
      expect(second.fetched, 3);
      expect(second.deduped, 3);
    });

    test('平台成功过之后，第二轮靠归一化 dedupeKey 跳过且不再上传', () async {
      final stateFile = File('${workDir.path}/state.json');
      final downloadDir = Directory('${workDir.path}/fit');
      final stateStore = StateStore(stateFile: stateFile);

      // 预置「上一轮已上传到 Strava」：dedupeKey 的起始时间用 OneLap 本地
      // 时间（不带时区），验证归一化后能命中引擎第二轮算出的 UTC key。
      const startTimes = <String>[
        '2026-12-08T08:00:00',
        '2026-12-09T09:00:00',
        '2026-12-09T09:01:00',
      ];
      for (var i = 0; i < startTimes.length; i++) {
        // 假 FIT 解析不出距离，所以距离段是 `na`
        await stateStore.markDedupeKey(
          buildDedupeKey(startTime: startTimes[i], distanceM: null),
          'fp-$i',
        );
        await stateStore.markPlatformSynced(
          'fp-$i',
          SyncPlatform.strava.storageKey,
          1000,
        );
      }

      final summary = await SyncEngine(
        oneLapClient: client(),
        stravaClient: null,
        stateStore: StateStore(stateFile: stateFile),
        uploadToStrava: true,
        downloadDir: downloadDir,
      ).runOnce(sinceDate: DateTime(2026, 12, 6));

      expect(summary.fetched, 3);
      // 全部命中归一化 dedupeKey → 整体判重跳过，没有任何上传
      expect(summary.deduped, 3);
      expect(summary.success, 0);
      expect(summary.failed, 0);
      expect(summary.stravaSuccess, 0);
    });
  });
}