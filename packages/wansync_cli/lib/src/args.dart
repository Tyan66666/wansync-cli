import 'dart:io';

import 'package:args/args.dart';

import 'cli_options.dart';

/// 解析命令行参数。返回 null 表示应显示 help/version 后退出 0。
CliOptions? parseArgs(List<String> args) {
  final parser = ArgParser()
    ..addOption('config', abbr: 'c', help: 'App 导出的配置文件 JSON 路径（必填）')
    ..addOption('lookback', help: '向后回看天数（覆盖配置内 lookbackDays）')
    ..addOption(
      'platform',
      help: '仅同步的平台，逗号分隔：strava,xingzhe,intervalsIcu,outbase',
    )
    ..addFlag('json', help: '以 JSON 输出结果', negatable: false)
    ..addOption('state-dir', help: 'state.json 与临时目录位置（默认 ~/.wansync）')
    ..addFlag(
      'gcj-correction',
      help:
          'GCJ-02 → WGS-84 坐标转换（默认用配置 sync.gcjCorrection 分平台开关；'
          '--gcj-correction 统一强制开 / --no-gcj-correction 统一强制关）',
      defaultsTo: null,
    )
    ..addFlag('verbose', abbr: 'v', help: '详细输出', negatable: false)
    ..addFlag('help', abbr: 'h', help: '显示帮助', negatable: false)
    ..addFlag('version', help: '显示版本', negatable: false);

  final ArgResults parsed;
  try {
    parsed = parser.parse(args);
  } on FormatException catch (e) {
    throw UsageException('参数错误: ${e.message}\n\n${usageText(parser)}');
  }

  if (parsed['help'] as bool) {
    stdout.writeln(usageText(parser));
    return null;
  }
  if (parsed['version'] as bool) {
    // release 构建用 `-D WANSYNC_VERSION=x.y.z` 注入 tag 版本；本地默认 0.1.0
    const buildVersion = String.fromEnvironment(
      'WANSYNC_VERSION',
      defaultValue: '0.1.0',
    );
    stdout.writeln('wansync $buildVersion');
    return null;
  }

  final configPath = parsed['config'] as String?;
  if (configPath == null || configPath.isEmpty) {
    throw UsageException('缺少 --config 参数（App 导出的配置文件路径）');
  }

  int? lookbackDays;
  final lookback = parsed['lookback'] as String?;
  if (lookback != null) {
    lookbackDays = int.tryParse(lookback);
    if (lookbackDays == null || lookbackDays < 0) {
      throw const UsageException('--lookback 必须是 >= 0 的整数');
    }
  }

  List<String>? platforms;
  final platform = parsed['platform'] as String?;
  if (platform != null) {
    platforms = platform
        .split(',')
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    const allowed = {'strava', 'xingzhe', 'intervalsIcu', 'outbase'};
    for (final p in platforms) {
      if (!allowed.contains(p)) {
        throw UsageException(
          '--platform 含未知平台: $p（可选: strava,xingzhe,intervalsIcu,outbase）',
        );
      }
    }
  }

  final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
  final stateDir = (parsed['state-dir'] as String?)?.isNotEmpty == true
      ? parsed['state-dir'] as String
      : '$home/.wansync';

  return CliOptions(
    configPath: configPath,
    lookbackDays: lookbackDays,
    platforms: platforms,
    jsonOutput: parsed['json'] as bool,
    stateDir: stateDir,
    verbose: parsed['verbose'] as bool,
    gcjCorrection: parsed['gcj-correction'] as bool?,
  );
}

String usageText(ArgParser parser) {
  return '''
用法: wansync sync [选项]

从 App 导出的配置 JSON 读取凭据，同步 OneLap 活动到各平台。

${parser.usage}

配置文件:
  --config 指向 App「设置 → 导出配置」生成的 JSON（也可手工编写，结构一致）：

  {
    "version": 1,                                // 格式版本，必须为 1
    "appVersion": "1.0.23",
    "exportedAt": "2026-08-16T00:00:00.000Z",
    "settings": {
      "onelap": {                                // 必填：数据源账号
        "username": "...",
        "password": "..."
      },
      "strava": {                                // uploadMode: "api"（token 自动刷新）或 "web"（cookie）
        "uploadMode": "api",
        "clientId": "...",
        "clientSecret": "...",
        "refreshToken": "...",
        "accessToken": "...",
        "expiresAt": "...",
        "webCookies": "..."                      // web 模式：App 登录后导出的 cookie
      },
      "xingzhe": {                               // 需先在 App 登录获得 sessionId
        "sessionId": "..."
      },
      "intervalsIcu": {
        "athleteId": "...",
        "apiKey": "..."
      },
      "outbase": {                               // 需先在 App 登录获得 sessionId
        "sessionId": "..."
      },
      "sync": {
        "lookbackDays": 3,                       // 默认回看天数
        "gcjCorrectionEnabled": false,           // 【旧】GCJ 纠偏，等价于只开 Strava
        "gcjCorrection": {                       // 分平台 GCJ-02 → WGS-84 纠偏开关
          "strava": false,
          "xingzhe": false,
          "intervalsIcu": false,
          "outbase": false
        },
        "uploadToStrava": true,                  // 各平台上送开关
        "uploadToXingzhe": false,
        "uploadToIntervalsIcu": false,
        "uploadToOutbase": false
      }
    }
  }

  说明:
  - onelap 必填；其余平台按 sync.uploadTo* 开关决定是否启用，也可用 --platform 临时覆盖
  - 旧配置只有 sync.gcjCorrectionEnabled 时按「仅 Strava 纠偏」处理
  - Strava 支持两种模式：api（token 自动刷新并回写）与 web（webCookies，过期需在 App 重新导出）
  - 配置文件支持 JSONC 注释（// 与 /* */），可直接参考 config.json.example 编写
  - 配置含账号密码与 token，请勿提交到版本库

示例:
  wansync sync --config app-config.json
  wansync sync -c app-config.json --lookback 7 --platform strava,xingzhe
  wansync sync -c app-config.json --json
''';
}
