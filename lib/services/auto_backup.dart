import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:sync/sync.dart';
import 'package:path_provider/path_provider.dart';

import '../state/fit_state.dart';
import 'backup_zip.dart';
import 'local_store.dart';

enum AutoBackupMode { off, workout, daily, weekly, sync }

class AutoBackup extends ChangeNotifier {
  AutoBackup._({bool? supported}) : _supportedOverride = supported;
  static final AutoBackup instance = AutoBackup._();

  @visibleForTesting
  factory AutoBackup.forTesting() => AutoBackup._(supported: true);

  final bool? _supportedOverride;

  static const _channel = MethodChannel('gymmane/backup');
  static const _key = 'autoBackup';
  static const _localPrefix = 'gymmane-auto-';
  static const _ledgerKey = 'syncLedger';
  static const _settle = Duration(seconds: 15);
  static const _every = Duration(minutes: 2);
  static const prefix = syncPrefix;
  static const keepOptions = [1, 3, 5, 10, 20];

  bool get supported => _supportedOverride ?? (!kIsWeb && Platform.isAndroid);

  AutoBackupMode mode = AutoBackupMode.off;
  String folderUri = '';
  String folderName = '';
  int keep = 5;
  DateTime? lastAt;
  int _lastCrc = 0;
  bool failed = false;
  bool running = false;
  int _seenSessions = -1;
  bool _syncEnabled = false;
  bool get syncEnabled => _syncEnabled;
  String device = '';
  final Map<String, int> _pulled = {};
  DateTime? pulledAt;
  int pulledCount = 0;
  bool pulling = false;
  bool _picking = false;
  Timer? _afterWorkout;
  SyncLedger ledger = SyncLedger();
  String _ledgerSaved = '';
  Timer? _soon;
  Timer? _ticker;
  bool _dirty = false;
  bool _busy = false;
  bool _again = false;
  bool _away = false;

  bool get hasFolder => folderUri.isNotEmpty;

  bool get keepsInSync => syncEnabled && supported && hasFolder && mode == AutoBackupMode.sync;

  bool get _liveBusy {
    final live = fit.session;
    return (live != null && !live.complete) || fit.recoveryLive != null;
  }

  void init() {
    _load();
    if (!supported) return;
    _seenSessions = fit.sessions.length;
    fit.addListener(_onFit);
    _dirty = true;
    unawaited(_checkFolder().then((_) async {
      if (!keepsInSync) {
        if (syncEnabled) await pull();
        return;
      }
      _startTicker();
      await syncNow();
    }));
    Timer(const Duration(seconds: 8), () {
      if (!keepsInSync) onLeave();
    });
  }

  void _loadLedger() {
    final raw = Store.instance.note(_ledgerKey);
    if (raw == null || raw.isEmpty) return;
    try {
      ledger = SyncLedger.fromJson(jsonDecode(raw)) ?? SyncLedger();
      _ledgerSaved = raw;
    } catch (_) {
      ledger = SyncLedger();
    }
  }

  void _saveLedger() {
    final raw = jsonEncode(ledger.toJson());
    if (raw == _ledgerSaved) return;
    _ledgerSaved = raw;
    Store.instance.setNote(_ledgerKey, raw);
  }

  void forgetHistory() {
    ledger.forget();
    _saveLedger();
    _pulled.clear();
    _lastCrc = 0;
    _save();
    if (keepsInSync) unawaited(syncNow());
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = null;
    if (!keepsInSync || _away) return;
    _ticker = Timer.periodic(_every, (_) => unawaited(syncNow()));
  }

  void onBack() {
    _away = false;
    if (!keepsInSync) return;
    _startTicker();
    unawaited(syncNow());
  }

  Future<void> syncNow() async {
    if (!keepsInSync) return;
    if (_busy) {
      _again = true;
      return;
    }
    _busy = true;
    try {
      if (!_liveBusy) await pull();
      if (_dirty) {
        _dirty = false;
        if (!await run()) _dirty = true;
      }
    } catch (e) {
      debugPrint('Folder sync failed: $e');
    } finally {
      _busy = false;
      if (_again) {
        _again = false;
        unawaited(syncNow());
      }
    }
  }

  void _load() {
    _loadLedger();
    final raw = Store.instance.note(_key);
    try {
      final j = raw == null || raw.isEmpty ? const <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
      mode = AutoBackupMode.values.asNameMap()[j['mode']] ?? AutoBackupMode.off;
      folderUri = j['uri'] as String? ?? '';
      folderName = j['name'] as String? ?? '';
      final k = (j['keep'] as num?)?.toInt() ?? 5;
      keep = keepOptions.contains(k) ? k : 5;
      final at = (j['at'] as num?)?.toInt();
      lastAt = at == null ? null : DateTime.fromMillisecondsSinceEpoch(at);
      _lastCrc = (j['crc'] as num?)?.toInt() ?? 0;
      failed = j['failed'] as bool? ?? false;
      _syncEnabled = j['syncEnabled'] as bool? ?? false;
      device = j['device'] as String? ?? '';
      ((j['pulled'] as Map?) ?? const {}).forEach((k, v) {
        if (k is String && v is num) _pulled[k] = v.toInt();
      });
      final pa = (j['pulledAt'] as num?)?.toInt();
      pulledAt = pa == null ? null : DateTime.fromMillisecondsSinceEpoch(pa);
      pulledCount = (j['pulledCount'] as num?)?.toInt() ?? 0;
    } catch (_) {}
    if (device.isEmpty) {
      _ensureDevice();
      _save();
    }
  }

  void _ensureDevice() {
    if (device.isNotEmpty) return;
    final r = math.Random.secure();
    device = String.fromCharCodes([for (var i = 0; i < 6; i++) 97 + r.nextInt(26)]);
    if (device == 'server') device = 'serves';
  }

  void setSyncEnabled(bool enabled) {
    if (running || pulling || enabled == syncEnabled) return;
    if (enabled) _ensureDevice();
    _syncEnabled = enabled;
    if (!enabled && mode == AutoBackupMode.sync) mode = AutoBackupMode.off;
    _startTicker();
    _lastCrc = 0;
    _save();
  }

  void _save() {
    Store.instance.setNote(
        _key,
        jsonEncode({
          'mode': mode.name,
          'uri': folderUri,
          'name': folderName,
          'keep': keep,
          if (lastAt != null) 'at': lastAt!.millisecondsSinceEpoch,
          'crc': _lastCrc,
          if (failed) 'failed': true,
          if (syncEnabled) 'syncEnabled': true,
          if (device.isNotEmpty) 'device': device,
          'pulled': _pulled,
          if (pulledAt != null) 'pulledAt': pulledAt!.millisecondsSinceEpoch,
          'pulledCount': pulledCount,
        }));
    notifyListeners();
  }

  Future<void> _checkFolder() async {
    if (!hasFolder) return;
    try {
      final ok = await _channel.invokeMethod<bool>('check', {'uri': folderUri}) ?? false;
      if (!ok && !failed) {
        failed = true;
        _save();
      }
    } catch (_) {}
  }

  Future<bool> pickFolder() async {
    if (running || pulling || _picking) return false;
    _picking = true;
    try {
      final picked = await _channel.invokeMapMethod<String, dynamic>('pick');
      if (picked == null) return false;
      ledger = SyncLedger();
      _saveLedger();
      folderUri = picked['uri'] as String? ?? '';
      folderName = picked['name'] as String? ?? '';
      failed = false;
      _lastCrc = 0;
      lastAt = null;
      _pulled.clear();
      pulledAt = null;
      pulledCount = 0;
      _picking = false;
      _save();
      _startTicker();
      if (keepsInSync) {
        _dirty = true;
        unawaited(syncNow());
      }
      return hasFolder;
    } catch (_) {
      return false;
    } finally {
      _picking = false;
    }
  }

  void setMode(AutoBackupMode m) {
    if (running || pulling || _picking) return;
    if (m == AutoBackupMode.sync) {
      _ensureDevice();
      _syncEnabled = true;
      _lastCrc = 0;
      _pulled.clear();
    }
    mode = m;
    _save();
    _startTicker();
    if (keepsInSync) {
      _dirty = true;
      unawaited(syncNow());
    }
  }

  void setKeep(int k) {
    if (!keepOptions.contains(k)) return;
    keep = k;
    _save();
  }

  void _onFit() {
    final count = fit.sessions.length;
    final grew = _seenSessions >= 0 && count > _seenSessions;
    _seenSessions = count;
    if (keepsInSync) {
      _dirty = true;
      _soon?.cancel();
      _soon = Timer(_settle, () => unawaited(syncNow()));
      return;
    }
    if (!grew || mode != AutoBackupMode.workout) return;
    _afterWorkout?.cancel();
    _afterWorkout = Timer(const Duration(seconds: 3), () => unawaited(run()));
  }

  bool get due {
    if (!hasFolder) return false;
    final last = lastAt;
    final now = DateTime.now();
    return switch (mode) {
      AutoBackupMode.off || AutoBackupMode.workout || AutoBackupMode.sync => false,
      AutoBackupMode.daily => last == null || DateTime(last.year, last.month, last.day) != DateTime(now.year, now.month, now.day),
      AutoBackupMode.weekly => last == null || now.difference(last) >= const Duration(days: 7),
    };
  }

  void onLeave() {
    if (keepsInSync) {
      _away = true;
      _ticker?.cancel();
      _ticker = null;
      _soon?.cancel();
      if (_dirty) unawaited(syncNow());
      return;
    }
    if (supported && due) unawaited(run());
  }

  Future<bool> run({bool force = false}) async {
    if (!supported || !hasFolder || running || pulling || _picking) return false;
    running = true;
    notifyListeners();
    var ok = false;
    try {
      ok = await _write(force);
    } catch (e) {
      debugPrint('AutoBackup failed: $e');
    }
    running = false;
    failed = !ok;
    _save();
    return ok;
  }

  Future<bool> _write(bool force) async {
    fit.persistNow();
    final crc = _fingerprint();
    if (!force && crc == _lastCrc && lastAt != null) {
      return true;
    }
    if (keepsInSync) {
      ledger.observe(localSyncState(), DateTime.now().millisecondsSinceEpoch);
      _saveLedger();
    }
    final zip = await buildBackupZip(ledger: keepsInSync ? ledger.exportJson() : null);
    if (!isValidBackupZip(zip)) return false;
    final now = DateTime.now();
    final prefix = syncEnabled ? '$syncPrefix$device-' : _localPrefix;
    final name = syncEnabled ? syncName(device, now) : '$_localPrefix${_stamp(now)}.zip';
    final tmp = File('${(await getTemporaryDirectory()).path}/$name');
    await tmp.writeAsBytes(zip, flush: true);
    try {
      final saved = await _channel.invokeMethod<bool>('write', {
            'uri': folderUri,
            'path': tmp.path,
            'name': name,
            'prefix': prefix,
            'keep': keep,
          }) ??
          false;
      if (!saved) return false;
    } finally {
      try {
        await tmp.delete();
      } catch (_) {}
    }
    lastAt = now;
    _lastCrc = crc;
    return true;
  }

  Future<int> pull() async {
    if (!supported ||
        !hasFolder ||
        !syncEnabled ||
        running ||
        pulling ||
        _picking ||
        _liveBusy) {
      return 0;
    }
    pulling = true;
    notifyListeners();
    var merged = 0;
    try {
      fit.persistNow();
      var expected = _fingerprint();
      var backedUp = lastAt != null && expected == _lastCrc;
      final baseline = lastAt;
      final names =
          await _channel.invokeListMethod<String>('list', {'uri': folderUri, 'prefix': syncPrefix}) ??
          const [];
      final newest = newestByDevice(names, self: device).values.toList()
        ..sort((a, b) => a.at.compareTo(b.at));
      for (final f in newest) {
        if (_liveBusy) break;
        final seen = _pulled[f.device] ?? 0;
        if (f.at.millisecondsSinceEpoch <= seen) continue;
        final tmp = File('${(await getTemporaryDirectory()).path}/pull-${f.name}');
        try {
          final ok =
              await _channel.invokeMethod<bool>('read', {
                'uri': folderUri,
                'name': f.name,
                'path': tmp.path,
              }) ??
              false;
          if (!ok) continue;
          final bytes = await tmp.readAsBytes();
          if (_fingerprint() != expected) backedUp = false;
          // A backup timestamp is not a local edit timestamp. Until current
          // edits have been backed up, keep local conflicts and merge new IDs.
          final result = await mergeBackupZip(
            bytes,
            ledger: keepsInSync ? ledger : null,
            incomingNewer: backedUp && baseline != null && f.at.isAfter(baseline),
          );
          if (result == null) continue;
          if (keepsInSync) _saveLedger();
          expected = _fingerprint();
          _pulled[f.device] = f.at.millisecondsSinceEpoch;
          if (result) merged++;
        } finally {
          try {
            await tmp.delete();
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('AutoBackup pull failed: $e');
    }
    pulling = false;
    if (merged > 0 || pulledAt == null) {
      pulledAt = DateTime.now();
      pulledCount = merged;
    }
    _save();
    return merged;
  }

  static int _fingerprint() => getCrc32(utf8.encode(jsonEncode(Store.finite(fit.toJson()))));

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _stamp(DateTime d) =>
      '${d.year}-${_two(d.month)}-${_two(d.day)}-${_two(d.hour)}${_two(d.minute)}${_two(d.second)}';
}
