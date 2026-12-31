import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:sync/sync.dart';

import 'media_store.dart';
import 'state_store.dart';

class PhoneSync {
  PhoneSync({required this.syncDir, required this.dataDir, required this.store, required this.media});

  final String syncDir;
  final String dataDir;
  final StateStore store;
  final MediaFiles media;

  static const device = 'server';
  static const keep = 3;
  static const _groups = {
    'noteMedia': ['notes'],
    'shotMedia': ['shots', 'bodyTl', 'timeline'],
    'momentMedia': ['moments'],
    'foodMedia': ['nutrition'],
    'passMedia': ['passes'],
  };
  static final _legacy = RegExp(r'^gymmane-auto--?\d{4}-\d{2}-\d{2}.*\.zip$');

  File get _meta => File('$dataDir/sync.meta.json');
  File get _ledgerFile => File('$dataDir/sync.ledger.json');

  final Map<String, int> _pulled = {};
  DateTime? lastImport;
  String? lastImportFile;
  DateTime? lastExport;
  String? lastError;
  Timer? _poll;
  Timer? _exportSoon;
  Future<void> _operations = Future.value();

  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _operations.then((_) => action());
    _operations = next.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return next;
  }
  SyncLedger _ledger = SyncLedger();
  String _ledgerSaved = '';
  String _metaSaved = '';
  final Map<String, (int, DateTime)> _unreadable = {};

  Future<void> start({Duration every = const Duration(seconds: 15)}) async {
    await Directory(syncDir).create(recursive: true);
    await _readMeta();
    await _readLedger();
    _observe();
    final saved = store.current.savedAt;
    if (saved != null && (lastExport == null || saved.isAfter(lastExport!))) changed();
    await scan();
    _poll = Timer.periodic(every, (_) => scan());
  }

  void stop() {
    _poll?.cancel();
    _exportSoon?.cancel();
  }

  Map<String, Object?> get info => {
        'enabled': true,
        'folder': Uri.file(Directory(syncDir).absolute.path).normalizePath().toFilePath(),
        'devices': _pulled.keys.toList(),
        if (lastImport != null) 'lastImport': lastImport!.toIso8601String(),
        if (lastImportFile != null) 'lastImportFile': lastImportFile,
        if (lastExport != null) 'lastExport': lastExport!.toIso8601String(),
        if (lastError != null) 'error': lastError,
      };

  Future<void> _readMeta() async {
    if (!await _meta.exists()) return;
    try {
      final m = jsonDecode(await _meta.readAsString()) as Map<String, dynamic>;
      lastImport = DateTime.tryParse(m['import'] as String? ?? '');
      lastImportFile = m['file'] as String?;
      lastExport = DateTime.tryParse(m['export'] as String? ?? '');
      ((m['pulled'] as Map?) ?? const {}).forEach((k, v) {
        if (k is String && v is num) _pulled[k] = v.toInt();
      });
    } catch (_) {}
  }

  void _writeMeta() {
    final text = jsonEncode({
      if (lastImport != null) 'import': lastImport!.toIso8601String(),
      if (lastImportFile != null) 'file': lastImportFile,
      if (lastExport != null) 'export': lastExport!.toIso8601String(),
      'pulled': _pulled,
    });
    if (text == _metaSaved) return;
    _replace(_meta, text);
    _metaSaved = text;
  }

  Future<void> _readLedger() async {
    if (!await _ledgerFile.exists()) return;
    try {
      _ledger = SyncLedger.fromJson(jsonDecode(await _ledgerFile.readAsString())) ?? SyncLedger();
    } catch (_) {}
  }

  void _writeLedger() {
    final text = jsonEncode(_ledger.toJson());
    if (text == _ledgerSaved) return;
    _replace(_ledgerFile, text);
    _ledgerSaved = text;
  }

  void _replace(File f, String text) {
    final tmp = File('${f.path}.tmp')..writeAsStringSync(text, flush: true);
    tmp.renameSync(f.path);
  }

  Map<String, dynamic> _observe() {
    final text = store.current.text;
    if (text == null) return {};
    final Map<String, dynamic> state;
    try {
      state = jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
    _ledger.observe(state, DateTime.now().millisecondsSinceEpoch);
    _ledger.gone.clear();
    _writeLedger();
    return state;
  }

  Future<List<(String, DateTime, File)>> _candidates() async {
    final dir = Directory(syncDir);
    if (!await dir.exists()) return const [];
    final names = <String, File>{};
    final legacy = <File>[];
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      if (name.startsWith('.')) continue;
      names[name] = f;
      if (_legacy.hasMatch(name)) legacy.add(f);
    }
    final out = <(String, DateTime, File)>[
      for (final e in newestByDevice(names.keys, self: device).entries) (e.key, e.value.at, names[e.value.name]!),
    ];
    File? old;
    DateTime? oldAt;
    for (final f in legacy) {
      final at = (await f.stat()).modified.toUtc();
      if (oldAt == null || at.isAfter(oldAt)) {
        old = f;
        oldAt = at;
      }
    }
    if (old != null) out.add(('legacy', oldAt!, old));
    out.sort((a, b) => a.$2.compareTo(b.$2));
    return out;
  }

  Future<bool> scan() => _serial(_scan);

  Future<bool> _scan() async {
    var merged = false;
    try {
      var baseline = store.current.savedAt;
      var revision = store.current.rev;
      for (final (dev, at, f) in await _candidates()) {
        if (at.millisecondsSinceEpoch <= (_pulled[dev] ?? 0)) continue;
        final size = await f.length();
        await Future<void>.delayed(const Duration(milliseconds: 600));
        final stat = await f.stat();
        if (stat.size != size) continue;
        final mark = (size, stat.modified);
        if (_unreadable[dev] == mark) continue;
        final bytes = await f.readAsBytes();
        if (store.current.rev != revision) baseline = store.current.savedAt;
        final beforeImport = store.current.rev;
        final result = await _mergeZip(
          bytes,
          incomingNewer: baseline == null || at.isAfter(baseline),
        );
        if (result == null) {
          if (store.current.rev != beforeImport) continue;
          _unreadable[dev] = mark;
          lastError = 'Could not read ${f.uri.pathSegments.last}';
          continue;
        }
        revision = store.current.rev;
        _pulled[dev] = at.millisecondsSinceEpoch;
        _unreadable.remove(dev);
        lastError = null;
        lastImport = DateTime.now().toUtc();
        lastImportFile = f.uri.pathSegments.last;
        if (result) merged = true;
      }
      _writeMeta();
      return merged;
    } catch (e) {
      lastError = '$e';
      return false;
    }
  }

  Future<bool?> mergeZip(Uint8List bytes, {required bool incomingNewer}) =>
      _serial(() => _mergeZip(bytes, incomingNewer: incomingNewer));

  Future<bool?> _mergeZip(
    Uint8List bytes, {
    required bool incomingNewer,
  }) async {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      return null;
    }
    ArchiveFile? json;
    for (final f in archive.files) {
      if (f.isFile && f.name.split('/').last == 'gymmane.json') json = f;
    }
    if (json == null) return null;
    final Map<String, dynamic> incoming;
    SyncLedger? theirs;
    try {
      final decoded = jsonDecode(utf8.decode(json.readBytes() ?? const []));
      if (decoded is! Map<String, dynamic>) return null;
      incoming = decoded;
      final stamps = archive.findFile(syncLedgerEntry)?.readBytes();
      if (stamps != null) theirs = SyncLedger.fromJson(jsonDecode(utf8.decode(stamps)));
      theirs?.gone.clear();
    } catch (_) {
      return null;
    }

    // Include queued browser writes before taking ownership of imported media.
    await store.idle;
    final snapshot = store.current;
    final local = _observe();
    final added = <String>{};
    Future<String?> save(String path) async {
      final data = archive.findFile(path)?.readBytes();
      if (data == null) return null;
      final ext = path.contains('.')
          ? path.substring(path.lastIndexOf('.') + 1).toLowerCase()
          : 'dat';
      return saveSyncMedia(
        bytes: data,
        fingerprint: getCrc32(data),
        extension: ext,
        read: media.read,
        write: (name, bytes) async {
          added.add(name);
          return media.write(name, bytes);
        },
      );
    }

    try {
      final localEx = (local['media'] as Map?) ?? const {};
      final exercise = <String, String>{};
      final exMap = incoming['media'];
      if (exMap is Map) {
        for (final e in exMap.entries) {
          if (e.key is! String ||
              e.value is! String ||
              localEx.containsKey(e.key)) {
            continue;
          }
          final name = await save(e.value as String);
          if (name == null) return null;
          exercise[e.key as String] = name;
        }
      }
      incoming['media'] = exercise;

      final used = stringsIn(
        mergeTracked(local, incoming, incomingNewer: incomingNewer, mine: _ledger, theirs: theirs).state,
      );
      final renames = <String, String>{};
      for (final group in _groups.keys) {
        final map = incoming[group];
        if (map is! Map) continue;
        for (final e in map.entries) {
          if (e.key is! String || e.value is! String || !used.contains(e.key)) {
            continue;
          }
          final name = await save(e.value as String);
          if (name == null) return null;
          renames[e.key as String] = name;
        }
      }
      final renamed = renameStrings(incoming, renames) as Map<String, dynamic>;
      final merge = mergeTracked(local, renamed, incomingNewer: incomingNewer, mine: _ledger, theirs: theirs);
      final merged = merge.state;
      if (store.current.rev != snapshot.rev) return null;
      if (sameState(local, merged)) {
        _ledger.adopt(merge, syncRecords(merged));
        _writeLedger();
        return false;
      }
      final result = await store.write(
        jsonEncode(merged),
        baseRev: snapshot.rev,
        source: 'phone',
      );
      if (result.conflict) return null;
      _ledger.adopt(merge, syncRecords(merged));
      _writeLedger();
      return true;
    } catch (_) {
      return null;
    } finally {
      // A simultaneous browser save may already reference one of these files.
      final current = store.current.text;
      final retained = current == null
          ? const <String>{}
          : stringsIn(jsonDecode(current));
      for (final name in added.difference(retained)) {
        try {
          await media.delete(name);
        } catch (_) {}
      }
    }
  }

  void changed() {
    _exportSoon?.cancel();
    _exportSoon = Timer(const Duration(seconds: 30), () => exportZip());
  }

  Future<bool> exportZip() => _serial(_exportZip);

  Future<bool> _exportZip() async {
    final text = store.current.text;
    if (text == null) return false;
    try {
      final data = _observe();
      if (data.isEmpty) return false;
      final stamps = jsonEncode(_ledger.exportJson());
      final archive = Archive();
      final added = <String>{};

      Future<String?> add(String name) async {
        final path = 'files/$name';
        if (added.contains(name)) return path;
        final bytes = await media.read(name);
        if (bytes == null) return null;
        archive.addFile(ArchiveFile.noCompress(path, bytes.length, bytes));
        added.add(name);
        return path;
      }

      final exercise = <String, String>{};
      final exMap = data['media'];
      if (exMap is Map) {
        for (final e in exMap.entries) {
          if (e.key is! String || e.value is! String) continue;
          final path = await add(e.value as String);
          if (path != null) exercise[e.key as String] = path;
        }
      }
      data['media'] = exercise;

      for (final entry in _groups.entries) {
        final found = <String, String>{};
        for (final key in entry.value) {
          for (final name in stringsIn(data[key])) {
            if (found.containsKey(name) || !MediaFiles.validName(name) || !await media.exists(name)) continue;
            final path = await add(name);
            if (path != null) found[name] = path;
          }
        }
        data[entry.key] = found;
      }

      archive
        ..addFile(ArchiveFile.string('gymmane.json', const JsonEncoder.withIndent('  ').convert(data)))
        ..addFile(ArchiveFile.string(syncLedgerEntry, stamps));
      final zip = ZipEncoder().encodeBytes(archive);
      final now = DateTime.now().toUtc();
      final name = syncName(device, now);
      final tmp = File('$syncDir/.$name.part');
      await tmp.writeAsBytes(zip, flush: true);
      await tmp.rename('$syncDir/$name');
      lastExport = now;
      await _prune();
      _writeMeta();
      return true;
    } catch (e) {
      lastError = '$e';
      return false;
    }
  }

  Future<void> _prune() async {
    final own = <SyncFile>[];
    await for (final f in Directory(syncDir).list()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      if (name.startsWith('.$syncPrefix$device-') && name.endsWith('.part')) {
        try {
          await f.delete();
        } catch (_) {}
        continue;
      }
      final s = SyncFile.parse(name);
      if (s != null && s.device == device) own.add(s);
    }
    own.sort((a, b) => b.at.compareTo(a.at));
    for (final s in own.skip(keep)) {
      try {
        await File('$syncDir/${s.name}').delete();
      } catch (_) {}
    }
  }
}
