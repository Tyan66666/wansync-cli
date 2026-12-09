import 'dart:convert';
import 'dart:io';

import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

void _writeState(File file, Map<String, dynamic> data) {
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(jsonEncode(data));
}

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('wansync-state-');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('buildDedupeKey / normalizeDedupeStartTime', () {
    test('OneLap 北京时间与 FIT UTC 时间生成同一个 key', () {
      final oneLapKey = buildDedupeKey(
        startTime: '2026-10-18T20:33:08',
        distanceM: 42195.4,
      );
      final fitKey = buildDedupeKey(
        startTime: '2026-10-18T12:33:08Z',
        distanceM: 42195.4,
      );
      expect(oneLapKey, fitKey);
      expect(oneLapKey, '2026-10-18T12:33:08Z_42195');
    });

    test('显式带时区偏移的时间同样归一化', () {
      expect(
        buildDedupeKey(startTime: '2026-10-18T20:33:08+08:00', distanceM: 1000),
        buildDedupeKey(startTime: '2026-10-18T12:33:08Z', distanceM: 1000),
      );
    });

    test('距离取整、缺失距离落 na，无法解析的时间原样保留', () {
      expect(
        buildDedupeKey(startTime: '2026-10-18T12:33:08Z', distanceM: 42195.4),
        endsWith('_42195'),
      );
      expect(
        buildDedupeKey(startTime: '2026-10-18T12:33:08Z', distanceM: null),
        endsWith('_na'),
      );
      expect(buildDedupeKey(startTime: ' unknown ', distanceM: null), 'unknown_na');
    });
  });

  group('StateStore 分平台纠偏 / 状态兼容', () {
    test('重置同步状态清空 synced 与 dedupeKeys，但保留历史', () async {
      final store = StateStore(stateFile: File('${tmp.path}/state.json'));
      await store.markPlatformSynced('fp-reset', 'strava', 42);
      await store.markDedupeKey('2026-10-18T12:33:08Z_42195', 'fp-reset');
      await store.saveSyncRecords([
        SyncRecord(
          fingerprint: 'fp-reset',
          sourceFilename: 'reset.fit',
          startTime: '2026-10-18T12:33:08Z',
          syncedAt: DateTime.parse('2026-10-18T13:00:00Z'),
          platformResults: [
            PlatformSyncResult(
              platform: SyncPlatform.strava,
              status: SyncStatus.success,
              remoteActivityId: 42,
              syncedAt: '2026-10-18T13:00:00Z',
            ),
          ],
        ),
      ]);

      expect(await store.isAlreadyUploaded('fp-reset', 'strava'), isTrue);
      expect(await store.isDedupeKey('2026-10-18T12:33:08Z_42195'), isTrue);

      await store.resetSyncState();

      expect(await store.isAlreadyUploaded('fp-reset', 'strava'), isFalse);
      expect(await store.isDedupeKey('2026-10-18T12:33:08Z_42195'), isFalse);
      expect(await store.loadSyncRecords(limit: 10), hasLength(1));
    });

    test('旧 state.json 也能读出 intervalsIcu 别名与旧 dedupeKey 格式', () async {
      final file = File('${tmp.path}/state.json');
      _writeState(file, {
        'synced': {
          'fp-legacy': {
            'platforms': {'intervalsIcu': 'success'},
            'synced_at': '2026-10-18T13:00:00.000Z',
          },
        },
        'history': <Map<String, dynamic>>[],
        'dedupeKeys': {
          '2026-10-18T12:33:08Z_42195_3600': {
            'fingerprint': 'fp-legacy',
            'synced_at': '2026-10-18T13:00:00.000Z',
            'platforms': {'intervalsIcu': 'success'},
          },
        },
      });

      final store = StateStore(stateFile: file);

      expect(
        await store.isAlreadyUploaded('fp-legacy', 'intervals_icu'),
        isTrue,
      );
      // 新格式 key（无 _duration 后缀）要能命中旧条目
      expect(await store.isDedupeKey('2026-10-18T12:33:08Z_42195'), isTrue);
      expect(
        await store.getDedupeKeyFingerprint('2026-10-18T12:33:08Z_42195'),
        'fp-legacy',
      );
      // OneLap 本地时间也要与 FIT UTC 的规范化 key 对上
      expect(await store.isDedupeKey('2026-10-18T20:33:08_42195'), isTrue);
    });

    test('clearPlatformStatus 同时清掉别名标记', () async {
      final store = StateStore(stateFile: File('${tmp.path}/state.json'));
      await store.markPlatformSynced('fp-clear', 'intervalsIcu', 7);
      expect(await store.isAlreadyUploaded('fp-clear', 'intervals_icu'), isTrue);

      await store.clearPlatformStatus('fp-clear', 'intervals_icu');

      expect(await store.isAlreadyUploaded('fp-clear', 'intervals_icu'), isFalse);
      expect(await store.getRemoteActivityId('fp-clear', 'intervalsIcu'), isNull);
    });

    test('写入标准 key 后多次读取不丢（新状态多轮稳定）', () async {
      final file = File('${tmp.path}/state.json');
      var store = StateStore(stateFile: file);
      await store.markPlatformSynced('fp-multi', 'intervalsIcu', 11);
      await store.markDedupeKey('2026-10-18T12:33:08Z_42195', 'fp-multi');

      for (var i = 0; i < 3; i++) {
        store = StateStore(stateFile: file);
        expect(
          await store.isAlreadyUploaded('fp-multi', 'intervals_icu'),
          isTrue,
        );
        expect(
          await store.isDedupeKey('2026-10-18T12:33:08Z_42195'),
          isTrue,
        );
      }
      final raw = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      final platforms =
          ((raw['synced'] as Map)['fp-multi'] as Map)['platforms'] as Map;
      expect(platforms.keys, contains('intervals_icu'));
      expect(platforms.keys, isNot(contains('intervalsIcu')));
    });
  });

  group('GcjCorrectionSettings', () {
    Map<String, String> settings({String legacy = '', Map<String, String>? per}) {
      return <String, String>{
        SettingsService.keyGcjCorrectionEnabled: legacy,
        if (per != null) ...per,
      };
    }

    test('分平台开关各自独立', () {
      final gcj = GcjCorrectionSettings.fromSettings(
        settings(
          per: {
            SettingsService.keyGcjCorrectionStrava: 'true',
            SettingsService.keyGcjCorrectionXingzhe: 'false',
            SettingsService.keyGcjCorrectionIntervalsIcu: 'true',
            SettingsService.keyGcjCorrectionOutbase: 'false',
          },
        ),
      );
      expect(gcj.strava, isTrue);
      expect(gcj.xingzhe, isFalse);
      expect(gcj.intervalsIcu, isTrue);
      expect(gcj.outbase, isFalse);
      expect(gcj.anyEnabled, isTrue);
    });

    test('旧单开关只作用于 Strava，且被显式分平台值覆盖', () {
      final legacyOnly = GcjCorrectionSettings.fromSettings(
        settings(legacy: 'true'),
      );
      expect(legacyOnly.strava, isTrue);
      expect(legacyOnly.xingzhe, isFalse);
      expect(legacyOnly.intervalsIcu, isFalse);
      expect(legacyOnly.outbase, isFalse);

      final overridden = GcjCorrectionSettings.fromSettings(
        settings(
          legacy: 'true',
          per: {
            SettingsService.keyGcjCorrectionStrava: 'false',
            SettingsService.keyGcjCorrectionXingzhe: 'true',
          },
        ),
      );
      expect(overridden.strava, isFalse);
      expect(overridden.xingzhe, isTrue);
    });

    test('forSyncPlatform 映射到 storageKey 对应平台', () {
      const gcj = GcjCorrectionSettings(
        strava: true,
        xingzhe: false,
        intervalsIcu: true,
        outbase: false,
      );
      expect(gcj.forSyncPlatform(SyncPlatform.strava), isTrue);
      expect(gcj.forSyncPlatform(SyncPlatform.xingzhe), isFalse);
      expect(gcj.forSyncPlatform(SyncPlatform.intervalsIcu), isTrue);
      expect(gcj.forSyncPlatform(SyncPlatform.outbase), isFalse);
    });

    test('toSettingsMap 往返一致', () {
      const original = GcjCorrectionSettings(
        strava: true,
        xingzhe: true,
        intervalsIcu: false,
        outbase: true,
      );
      final roundTripped = GcjCorrectionSettings.fromSettings(
        original.toSettingsMap(),
      );
      expect(roundTripped.strava, isTrue);
      expect(roundTripped.xingzhe, isTrue);
      expect(roundTripped.intervalsIcu, isFalse);
      expect(roundTripped.outbase, isTrue);
    });
  });

  group('ConfigService 分平台纠偏导入导出', () {
    test('旧配置（只有 gcjCorrectionEnabled）导入后只开 Strava', () {
      final map = ConfigService.settingsFromJson({
        'sync': {'gcjCorrectionEnabled': true},
      });
      expect(map[SettingsService.keyGcjCorrectionStrava], 'true');
      expect(map[SettingsService.keyGcjCorrectionXingzhe], 'false');
      expect(map[SettingsService.keyGcjCorrectionIntervalsIcu], 'false');
      expect(map[SettingsService.keyGcjCorrectionOutbase], 'false');
      // 旧 key 也同步成 Strava 的值，兼容只认旧 key 的消费方
      expect(map[SettingsService.keyGcjCorrectionEnabled], 'true');
    });

    test('新配置带 gcjCorrection 时按分平台值读取，缺失的字段回退旧开关', () {
      final map = ConfigService.settingsFromJson({
        'sync': {
          'gcjCorrectionEnabled': true,
          'gcjCorrection': {
            'strava': false,
            'xingzhe': true,
            // intervalsIcu / outbase 故意缺失
          },
        },
      });
      expect(map[SettingsService.keyGcjCorrectionStrava], 'false');
      expect(map[SettingsService.keyGcjCorrectionXingzhe], 'true');
      // 旧开关只回退给 Strava；其它平台缺失即 false
      expect(map[SettingsService.keyGcjCorrectionIntervalsIcu], 'false');
      expect(map[SettingsService.keyGcjCorrectionOutbase], 'false');
    });

    test('导出配置包含分平台段，且 gcjCorrectionEnabled 等价于 Strava', () async {
      final store = MapSettingsStore({
        SettingsService.keyGcjCorrectionStrava: 'false',
        SettingsService.keyGcjCorrectionXingzhe: 'true',
        SettingsService.keyGcjCorrectionIntervalsIcu: 'true',
        SettingsService.keyGcjCorrectionOutbase: 'false',
      });
      final service = ConfigService(
        settingsService: SettingsService(store: store),
      );
      final json =
          jsonDecode(await service.exportConfig()) as Map<String, dynamic>;
      final sync = json['settings']['sync'] as Map<String, dynamic>;
      expect(sync['gcjCorrectionEnabled'], isFalse);
      expect(sync['gcjCorrection'], {
        'strava': false,
        'xingzhe': true,
        'intervalsIcu': true,
        'outbase': false,
      });
    });

    test('导出→再导入，分平台纠偏保持一致（多轮不丢）', () async {
      final store = MapSettingsStore({
        SettingsService.keyGcjCorrectionStrava: 'false',
        SettingsService.keyGcjCorrectionXingzhe: 'true',
        SettingsService.keyGcjCorrectionIntervalsIcu: 'false',
        SettingsService.keyGcjCorrectionOutbase: 'true',
      });
      final exported = await ConfigService(
        settingsService: SettingsService(store: store),
      ).exportConfig();

      final second = MapSettingsStore();
      await ConfigService(
        settingsService: SettingsService(store: second),
      ).importConfig(exported);
      final readBack = await second.readAll();

      for (final key in SettingsService.gcjCorrectionKeys) {
        expect(readBack[key], (await store.readAll())[key], reason: key);
      }
    });
  });

  group('SyncFailureFormatter 分平台提示', () {
    test('行者会话失效提示重新登录', () {
      final text = SyncFailureFormatter.toUserMessage(
        '行者 上传失败 (ride.fit): XingzhePermanentError: 行者登录已失效(401)',
      );
      expect(text, contains('行者'));
      expect(text, contains('重新登录'));
    });

    test('Intervals.icu 鉴权失败提示更新 API Key', () {
      final text = SyncFailureFormatter.toUserMessage(
        'Intervals.icu 上传失败 (ride.fit): HTTP 403',
      );
      expect(text, contains('API Key'));
    });

    test('无平台前缀的旧格式仍按 Strava 处理', () {
      final text = SyncFailureFormatter.toUserMessage('上传失败 (ride.fit): HTTP 503');
      expect(text, contains('Strava'));
      expect(text, contains('暂时不可用'));
    });

    test('无法解析的文案给通用兜底', () {
      expect(
        SyncFailureFormatter.toUserMessage('随便一句'),
        contains('请稍后重试'),
      );
    });
  });

  group('SyncSummary 取数诊断', () {
    test('OTM 导入失败优先于计数，空结果标题归因于导入', () {
      const summary = SyncSummary(
        fetched: 0,
        deduped: 0,
        success: 0,
        failed: 0,
        serverReturned: 0,
        otmImported: 5,
        otmImportError: 'HTTP 502',
      );
      expect(summary.otmImportNote, 'OTM 导入失败：HTTP 502');
      expect(summary.emptyResultTitle, contains('OTM 导入失败'));
      expect(summary.emptyResultHint, contains('OTM 预导入没成功'));
    });

    test('服务端有记录但全被过滤时不归因于导入', () {
      const summary = SyncSummary(
        fetched: 0,
        deduped: 0,
        success: 0,
        failed: 0,
        serverReturned: 3,
        outOfRange: 3,
        rangeStart: '2026-10-01',
        rangeEnd: '2026-10-09',
        otmImported: 2,
      );
      expect(summary.filteredOut, 3);
      expect(summary.emptyResultTitle, 'OneLap 暂无该时段的记录');
      expect(summary.emptyResultHint, contains('服务端返回 3 条'));
      expect(summary.emptyResultHint, contains('OTM 已导入2条'));
    });

    test('Banner 概览行带上范围外 / 时间无效 / 导入计数', () {
      final banner = SyncResultBanner.fromSyncSummary(
        const SyncSummary(
          fetched: 4,
          deduped: 1,
          success: 3,
          failed: 0,
          serverReturned: 9,
          outOfRange: 2,
          invalidRecords: 1,
          otmImported: 4,
        ),
      );
      expect(banner.serverReturned, 9);
      expect(banner.otmImportNote, 'OTM 已导入4条');
      expect(banner.summaryLine, contains('2条早于范围'));
      expect(banner.summaryLine, contains('1条时间无效'));
      expect(banner.summaryLine, contains('OTM 已导入4条'));
    });

    test('Banner JSON 往返保留诊断字段', () {
      final banner = SyncResultBanner.fromSyncSummary(
        const SyncSummary(
          fetched: 1,
          deduped: 0,
          success: 1,
          failed: 0,
          serverReturned: 5,
          outOfRange: 1,
          invalidRecords: 2,
          rangeStart: '2026-10-01',
          rangeEnd: '2026-10-09',
          otmImported: 3,
          otmImportError: 'HTTP 500',
        ),
      );
      final restored = SyncResultBanner.fromJson(
        jsonDecode(jsonEncode(banner.toJson())) as Map<String, dynamic>,
      );
      expect(restored.serverReturned, 5);
      expect(restored.outOfRange, 1);
      expect(restored.invalidRecords, 2);
      expect(restored.rangeStart, '2026-10-01');
      expect(restored.rangeEnd, '2026-10-09');
      expect(restored.otmImported, 3);
      expect(restored.otmImportError, 'HTTP 500');
    });
  });

  group('SyncPlatform.storageKey', () {
    test('Intervals.icu 统一存为 intervals_icu', () {
      expect(SyncPlatform.strava.storageKey, 'strava');
      expect(SyncPlatform.xingzhe.storageKey, 'xingzhe');
      expect(SyncPlatform.intervalsIcu.storageKey, 'intervals_icu');
      expect(SyncPlatform.outbase.storageKey, 'outbase');
    });
  });
}