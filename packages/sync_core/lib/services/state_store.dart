import 'dart:convert';
import 'dart:io';
import '../models/sync_record.dart';
import '../models/sync_result_banner.dart';
import 'dedupe_service.dart';

class StateStore {
  /// 状态文件路径（CLI 注入；不传时用系统临时目录，便于测试）。
  final File stateFile;

  StateStore({File? stateFile})
    : stateFile =
          stateFile ?? File('${Directory.systemTemp.path}/wansync/state.json');

  String _fallbackHistoryIdentity(SyncRecord record) {
    return 'fallback:${record.startTime}:${record.sourceFilename}';
  }

  Map<String, dynamic>? _cache;
  DateTime? _cacheTime;
  static const Duration _cacheTtl = Duration(seconds: 30);

  void invalidateCache() {
    _cache = null;
    _cacheTime = null;
  }

  String _historyIdentity(SyncRecord record) {
    if (record.fingerprint.isNotEmpty) return 'fp:${record.fingerprint}';
    return _fallbackHistoryIdentity(record);
  }

  bool _historyMatches(SyncRecord left, SyncRecord right) {
    return _historyIdentity(left) == _historyIdentity(right) ||
        _fallbackHistoryIdentity(left) == _fallbackHistoryIdentity(right);
  }

  Future<File> _stateFile() async => stateFile;

  Future<Map<String, dynamic>> _load() async {
    if (_cache != null && _cacheTime != null) {
      if (DateTime.now().difference(_cacheTime!) < _cacheTtl) {
        return _cache!;
      }
    }

    final file = await _stateFile();
    if (!await file.exists()) {
      final empty = {
        'synced': {},
        'history': <Map<String, dynamic>>[],
        'dedupeKeys': <String, dynamic>{},
      };
      _cache = empty;
      _cacheTime = DateTime.now();
      return empty;
    }
    try {
      final data =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      data.putIfAbsent('synced', () => <String, dynamic>{});
      data.putIfAbsent('history', () => <Map<String, dynamic>>[]);
      data.putIfAbsent('dedupeKeys', () => <String, dynamic>{});
      _cache = data;
      _cacheTime = DateTime.now();
      return data;
    } catch (_) {
      final fallback = {
        'synced': {},
        'history': <Map<String, dynamic>>[],
        'dedupeKeys': <String, dynamic>{},
      };
      _cache = fallback;
      _cacheTime = DateTime.now();
      return fallback;
    }
  }

  Future<void> _save(Map<String, dynamic> data) async {
    invalidateCache();
    final file = await _stateFile();
    await file.writeAsString(jsonEncode(data));
  }

  Future<bool> isSynced(String fingerprint) async {
    final data = await _load();
    return (data['synced'] as Map).containsKey(fingerprint);
  }

  /// `state.json` 里平台的标准存储 key。
  ///
  /// 分享导入上传曾把 Intervals.icu 存成 `intervalsIcu`，自动同步用
  /// `intervals_icu`；两种拼写必须解析到同一份状态。
  static String _canonicalPlatform(String platform) {
    return platform == 'intervalsIcu' ? 'intervals_icu' : platform;
  }

  /// 某平台可能被存过的所有存储 key（含历史别名），标准 key 排第一。
  static List<String> _platformAliases(String platform) {
    return _canonicalPlatform(platform) == 'intervals_icu'
        ? const <String>['intervals_icu', 'intervalsIcu']
        : <String>[_canonicalPlatform(platform)];
  }

  /// 检查某 fingerprint 是否已成功上传到指定平台。
  /// 优先用 dedupeKey 查（稳定 key）；fallback 到 synced 指纹表。
  Future<bool> isAlreadyUploaded(String fingerprint, String platform) async {
    final data = await _load();
    final aliases = _platformAliases(platform);
    // 1. 优先查 dedupeKeys（稳定的，按 startTime+distance 生成）
    final dedupeKeys = data['dedupeKeys'] as Map?;
    if (dedupeKeys != null) {
      for (final entry in dedupeKeys.entries) {
        final v = entry.value;
        if (v is Map && (v['fingerprint'] as String?) == fingerprint) {
          final platforms = v['platforms'] as Map?;
          if (aliases.any((alias) => platforms?[alias] == 'success')) {
            return true;
          }
        }
      }
    }
    // 2. fallback：查 synced 指纹表（老格式兼容）
    final synced = (data['synced'] as Map)[fingerprint] as Map?;
    if (synced != null) {
      final platforms = synced['platforms'] as Map?;
      return aliases.any((alias) => platforms?[alias] == 'success');
    }
    return false;
  }

  Future<int?> getRemoteActivityId(String fingerprint, String platform) async {
    final data = await _load();
    final synced = (data['synced'] as Map)[fingerprint] as Map?;
    if (synced == null) return null;
    for (final alias in _platformAliases(platform)) {
      final id = synced['${alias}_activity_id'];
      if (id is int) return id;
      if (id is num) return id.toInt();
    }
    return null;
  }

  Future<void> clearPlatformStatus(String fingerprint, String platform) async {
    final data = await _load();
    final aliases = _platformAliases(platform);

    // 1. Clear synced table
    final synced = (data['synced'] as Map)[fingerprint] as Map?;
    if (synced != null) {
      final platforms = synced['platforms'] as Map?;
      for (final alias in aliases) {
        platforms?.remove(alias);
        synced.remove('${alias}_activity_id');
      }
    }

    // 2. Clear dedupeKeys
    final dedupeKeys = data['dedupeKeys'] as Map?;
    if (dedupeKeys != null) {
      for (final entry in dedupeKeys.entries) {
        final v = entry.value;
        if (v is Map && (v['fingerprint'] as String?) == fingerprint) {
          final platforms = v['platforms'] as Map?;
          for (final alias in aliases) {
            platforms?.remove(alias);
          }
          break;
        }
      }
    }
    await _save(data);
  }

  Future<void> markSynced(String fingerprint, int? stravaActivityId) async {
    final data = await _load();
    final synced = (data['synced'] as Map)[fingerprint] as Map? ?? {};
    synced['strava_activity_id'] = stravaActivityId;
    synced['synced_at'] = DateTime.now().toUtc().toIso8601String();
    (data['synced'] as Map)[fingerprint] = synced;
    await _save(data);
  }

  Future<void> markPlatformSynced(
    String fingerprint,
    String platform,
    int? remoteActivityId,
  ) async {
    final data = await _load();
    final canonicalPlatform = _canonicalPlatform(platform);
    final synced = (data['synced'] as Map)[fingerprint] as Map? ?? {};
    synced['platforms'] ??= {};
    (synced['platforms'] as Map)[canonicalPlatform] = 'success';
    synced['synced_at'] = DateTime.now().toUtc().toIso8601String();
    if (remoteActivityId != null) {
      synced['${canonicalPlatform}_activity_id'] = remoteActivityId;
    }
    (data['synced'] as Map)[fingerprint] = synced;

    final dedupeKeys = data['dedupeKeys'] as Map?;
    if (dedupeKeys != null) {
      for (final entry in dedupeKeys.entries) {
        final v = entry.value;
        if (v is Map && (v['fingerprint'] as String?) == fingerprint) {
          (v['platforms'] as Map? ?? {})[canonicalPlatform] = 'success';
          break;
        }
      }
    }
    await _save(data);
  }

  /// 清空所有平台的已同步标记与 dedupeKey。
  ///
  /// 同步历史有意保留，用户仍能看到重置前上传过什么；下一次同步会把所有
  /// 活动当作未同步，重新上传到所有已启用平台。
  Future<void> resetSyncState() async {
    final data = await _load();
    data['synced'] = <String, dynamic>{};
    data['dedupeKeys'] = <String, dynamic>{};
    await _save(data);
  }

  Future<String?> lastSuccessSyncTime() async {
    final data = await _load();
    final synced = data['synced'] as Map;
    if (synced.isEmpty) return null;
    return synced.values
        .map((e) => (e as Map)['synced_at'] as String)
        .reduce((a, b) => a.compareTo(b) >= 0 ? a : b);
  }

  /// 是否已有该 dedupeKey 的记录（按归一化起始时间 + 距离匹配，兼容旧格式）。
  /// 同时存 fingerprint 用于后续运行按平台判断（`isAlreadyUploaded` 查询 synced 指纹表）。
  Future<bool> isDedupeKey(String dedupeKey) async {
    final data = await _load();
    final dedupeKeys = (data['dedupeKeys'] as Map?) ?? {};
    return _matchDedupeKey(dedupeKeys, dedupeKey) != null;
  }

  /// 获取 dedupeKey 对应的指纹（用于按平台跳过判断）
  Future<String?> getDedupeKeyFingerprint(String dedupeKey) async {
    final data = await _load();
    final dedupeKeys = (data['dedupeKeys'] as Map?) ?? {};
    final matchedKey = _matchDedupeKey(dedupeKeys, dedupeKey);
    if (matchedKey == null) return null;
    final entry = dedupeKeys[matchedKey];
    if (entry is! Map) return null;
    return entry['fingerprint'] as String?;
  }

  /// 用规范化后的 key 去匹配已存的 key。
  ///
  /// 旧格式 key 尾部多一段 `_timeSeconds`，起始时间也可能是未归一化的
  /// OneLap 本地时间；所以按「归一化起始时间 + 距离」比较，而不是按字符串。
  static String? _matchDedupeKey(Map dedupeKeys, String dedupeKey) {
    if (dedupeKeys.containsKey(dedupeKey)) {
      return dedupeKey;
    }
    final (String, String)? candidates = _splitDedupeKey(dedupeKey);
    if (candidates == null) {
      return null;
    }
    for (final key in dedupeKeys.keys) {
      final (String, String)? stored = _splitDedupeKey('$key');
      if (stored == null) {
        continue;
      }
      if (stored.$1 == candidates.$1 && stored.$2 == candidates.$2) {
        return '$key';
      }
    }
    return null;
  }

  /// 把 `{startTime}_{distance}[_{duration}]` 拆成归一化起始时间与距离。
  /// 不符合格式的 key 返回 null。
  static (String, String)? _splitDedupeKey(String key) {
    final List<String> parts = key.split('_');
    if (parts.length < 2 || parts[0].isEmpty) {
      return null;
    }
    return (normalizeDedupeStartTime(parts[0]), parts[1]);
  }

  /// 同步成功后保存 dedupeKey（防止指纹变化导致的重复上传）。
  /// 只在至少有一个平台成功时才调用。
  /// 若 dedupeKey 已存在（之前已同步过），不覆盖旧指纹（保持稳定性）。
  Future<void> markDedupeKey(String dedupeKey, String fingerprint) async {
    final data = await _load();
    final existing = (data['dedupeKeys'] as Map?)?[dedupeKey];
    if (existing != null) return; // 已有则不覆盖，保持首次成功的指纹稳定
    (data['dedupeKeys'] as Map? ?? {})[dedupeKey] = {
      'fingerprint': fingerprint,
      'synced_at': DateTime.now().toUtc().toIso8601String(),
      'platforms':
          <String, String>{}, // 初始化 platforms，后续 markPlatformSynced 会填充
    };
    await _save(data);
  }

  Future<void> saveSyncRecords(List<SyncRecord> records) async {
    final data = await _load();
    final history = (data['history'] as List).cast<Map<String, dynamic>>();

    for (final record in records) {
      final existingIdx = history.indexWhere(
        (r) => _historyMatches(SyncRecord.fromJson(r), record),
      );
      if (existingIdx >= 0) {
        final existingRecord = SyncRecord.fromJson(history[existingIdx]);
        history[existingIdx] = existingRecord.mergeWith(record).toJson();
      } else {
        history.insert(0, record.toJson());
      }
    }

    if (history.length > 500) {
      data['history'] = history.sublist(0, 500);
    } else {
      data['history'] = history;
    }

    await _save(data);
  }

  Future<List<SyncRecord>> loadSyncRecords({
    DateTime? from,
    DateTime? to,
    int limit = 100,
  }) async {
    final data = await _load();
    final history = (data['history'] as List).cast<Map<String, dynamic>>();

    final filtered = history.where((r) {
      final syncedAt = DateTime.tryParse(r['syncedAt'] ?? '');
      if (syncedAt == null) return false;
      if (from != null && syncedAt.isBefore(from)) return false;
      if (to != null && syncedAt.isAfter(to)) return false;
      return true;
    }).toList();

    final Map<String, SyncRecord> merged = {};
    for (final r in filtered) {
      final record = SyncRecord.fromJson(r);
      final existingKey = merged.keys.cast<String?>().firstWhere(
        (key) => key != null && _historyMatches(merged[key]!, record),
        orElse: () => null,
      );
      if (existingKey != null) {
        merged[existingKey] = merged[existingKey]!.mergeWith(record);
      } else {
        merged[_historyIdentity(record)] = record;
      }
    }

    final result = merged.values.toList();

    result.sort((a, b) {
      final ta = DateTime.tryParse(a.startTime) ?? DateTime(1970);
      final tb = DateTime.tryParse(b.startTime) ?? DateTime(1970);
      return tb.compareTo(ta);
    });

    return result.take(limit).toList();
  }

  Future<void> clearHistory() async {
    final data = await _load();
    data['history'] = <Map<String, dynamic>>[];
    await _save(data);
  }

  static const int _bannerKeepLimit = 7;

  Future<void> saveSyncResultBanner(SyncResultBanner banner) async {
    final data = await _load();
    final banners =
        (data['banners'] as List?)?.cast<Map<String, dynamic>>() ?? [];

    banners.insert(0, banner.toJson());

    if (banners.length > _bannerKeepLimit) {
      data['banners'] = banners.sublist(0, _bannerKeepLimit);
    } else {
      data['banners'] = banners;
    }
    await _save(data);
  }

  Future<List<SyncResultBanner>> loadSyncResultBanners({int? limit}) async {
    final data = await _load();
    final banners =
        (data['banners'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final result = banners.map((b) => SyncResultBanner.fromJson(b)).toList()
      ..sort((a, b) => b.syncedAt.compareTo(a.syncedAt)); // 最新的在前
    return limit != null ? result.take(limit).toList() : result;
  }

  Future<void> deleteSyncResultBanner(String bannerId) async {
    final data = await _load();
    final banners =
        (data['banners'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    banners.removeWhere((b) => b['id'] == bannerId);
    data['banners'] = banners;
    await _save(data);
  }

  Future<void> clearSyncResultBanners() async {
    final data = await _load();
    data['banners'] = <Map<String, dynamic>>[];
    await _save(data);
  }
}
