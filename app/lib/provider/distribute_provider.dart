import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:file_selector/file_selector.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/send_ignore.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/metadata.dart';
import 'package:localsend_isolates/util/content_uri_helper.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';
import 'package:path/path.dart' as p;
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();
final _naturalSegmentRegex = RegExp(r'(\d+|\D+)');
const _prefsDistributeSplitMode = 'ls_distribute_split_mode';
const _prefsDistributeDispatchMode = 'ls_distribute_dispatch_mode';
const _prefsDistributePoolViewMode = 'ls_distribute_pool_view_mode';
const _prefsDistributeSortByName = 'ls_distribute_sort_by_name';
const _prefsDistributeDeleteAfterSend = 'ls_distribute_delete_after_send';

enum DistributeSplitMode {
  contiguous,
  roundRobin,
}

enum DistributeDispatchMode {
  sequential,
  parallel,
}

enum DistributePoolViewMode {
  card,
  list,
}

enum DistributeDevicePhase {
  idle,
  queued,
  sending,
  finished,
  failed,
  canceled,
}

class DistributeFileItem {
  final String id;
  final CrossFile file;
  final int orderIndex;

  const DistributeFileItem({
    required this.id,
    required this.file,
    required this.orderIndex,
  });

  DistributeFileItem copyWith({
    int? orderIndex,
  }) {
    return DistributeFileItem(
      id: id,
      file: file,
      orderIndex: orderIndex ?? this.orderIndex,
    );
  }
}

class DistributeDeviceRecord {
  final List<String> fileIds;
  final DistributeDevicePhase phase;
  final String? statusMessage;
  final bool expanded;

  const DistributeDeviceRecord({
    this.fileIds = const [],
    this.phase = DistributeDevicePhase.idle,
    this.statusMessage,
    this.expanded = false,
  });

  DistributeDeviceRecord copyWith({
    List<String>? fileIds,
    DistributeDevicePhase? phase,
    String? statusMessage,
    bool clearStatusMessage = false,
    bool? expanded,
  }) {
    return DistributeDeviceRecord(
      fileIds: fileIds ?? this.fileIds,
      phase: phase ?? this.phase,
      statusMessage: clearStatusMessage ? null : (statusMessage ?? this.statusMessage),
      expanded: expanded ?? this.expanded,
    );
  }
}

int compareNaturalFileName(String a, String b) {
  final aParts = _naturalSegmentRegex.allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
  final bParts = _naturalSegmentRegex.allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();
  final len = aParts.length < bParts.length ? aParts.length : bParts.length;
  for (var i = 0; i < len; i++) {
    final ap = aParts[i];
    final bp = bParts[i];
    final an = BigInt.tryParse(ap);
    final bn = BigInt.tryParse(bp);
    final cmp = (an != null && bn != null) ? an.compareTo(bn) : ap.compareTo(bp);
    if (cmp != 0) {
      return cmp;
    }
  }
  return aParts.length != bParts.length ? aParts.length.compareTo(bParts.length) : a.compareTo(b);
}

final distributeProvider = ChangeNotifierProvider((ref) => DistributeNotifier());

class DistributeNotifier extends ChangeNotifier {
  final List<DistributeFileItem> _allFiles = [];
  final Map<String, DistributeFileItem> _fileById = {};
  final Set<String> _selectedPoolFileIds = {};
  final Set<String> _excludedDeviceFingerprints = {};
  final Map<String, DistributeDeviceRecord> _deviceRecords = {};
  final Set<String> _activeSendingFingerprints = {};
  final Set<String> _canceledFingerprints = {};

  DistributeSplitMode _splitMode = DistributeSplitMode.contiguous;
  DistributeDispatchMode _dispatchMode = DistributeDispatchMode.sequential;
  DistributePoolViewMode _poolViewMode = DistributePoolViewMode.card;
  bool _sortByName = true;
  bool _deleteAfterSend = false;
  bool _isDispatching = false;
  bool _cancelAllRequested = false;
  bool _prefsDirty = false;

  DistributeNotifier() {
    unawaited(_loadPrefs());
  }

  Future<void> _loadPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_prefsDirty) {
        return;
      }
      final savedSplit = prefs.getString(_prefsDistributeSplitMode);
      if (savedSplit != null) {
        final match = DistributeSplitMode.values.firstWhereOrNull((m) => m.name == savedSplit);
        if (match != null) {
          _splitMode = match;
        }
      }
      final savedDispatch = prefs.getString(_prefsDistributeDispatchMode);
      if (savedDispatch != null) {
        final match = DistributeDispatchMode.values.firstWhereOrNull((m) => m.name == savedDispatch);
        if (match != null) {
          _dispatchMode = match;
        }
      }
      final savedView = prefs.getString(_prefsDistributePoolViewMode);
      if (savedView != null) {
        final match = DistributePoolViewMode.values.firstWhereOrNull((m) => m.name == savedView);
        if (match != null) {
          _poolViewMode = match;
        }
      }
      final savedSort = prefs.getBool(_prefsDistributeSortByName);
      if (savedSort != null) {
        _sortByName = savedSort;
      }
      final savedDelete = prefs.getBool(_prefsDistributeDeleteAfterSend);
      if (savedDelete != null) {
        _deleteAfterSend = savedDelete;
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _savePrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsDistributeSplitMode, _splitMode.name);
      await prefs.setString(_prefsDistributeDispatchMode, _dispatchMode.name);
      await prefs.setString(_prefsDistributePoolViewMode, _poolViewMode.name);
      await prefs.setBool(_prefsDistributeSortByName, _sortByName);
      await prefs.setBool(_prefsDistributeDeleteAfterSend, _deleteAfterSend);
    } catch (_) {}
  }

  List<DistributeFileItem> get allFiles => List.unmodifiable(_allFiles);
  DistributeSplitMode get splitMode => _splitMode;
  DistributeDispatchMode get dispatchMode => _dispatchMode;
  DistributePoolViewMode get poolViewMode => _poolViewMode;
  bool get sortByName => _sortByName;
  bool get deleteAfterSend => _deleteAfterSend;
  bool get isDispatching => _isDispatching;

  Set<String> get assignedFileIds {
    final result = <String>{};
    for (final record in _deviceRecords.values) {
      result.addAll(record.fileIds);
    }
    return result;
  }

  List<DistributeFileItem> get poolFiles {
    final assigned = assignedFileIds;
    return _allFiles.where((item) => !assigned.contains(item.id)).toList();
  }

  Set<String> get selectedPoolFileIds {
    final poolIds = poolFiles.map((e) => e.id).toSet();
    return _selectedPoolFileIds.where(poolIds.contains).toSet();
  }

  int get totalFileCount => _allFiles.length;
  int get assignedFileCount => assignedFileIds.length;
  int get pendingPoolCount => poolFiles.length;

  DistributeFileItem? getFileById(String id) => _fileById[id];

  bool isDeviceSelected(String fingerprint) => !_excludedDeviceFingerprints.contains(fingerprint);

  bool isDeviceSending(String fingerprint) => _activeSendingFingerprints.contains(fingerprint);

  DistributeDeviceRecord getDeviceRecord(String fingerprint) {
    return _deviceRecords[fingerprint] ?? const DistributeDeviceRecord();
  }

  List<DistributeFileItem> getAssignedFiles(String fingerprint) {
    final ids = _deviceRecords[fingerprint]?.fileIds ?? const [];
    final result = <DistributeFileItem>[];
    for (final id in ids) {
      final item = _fileById[id];
      if (item != null) {
        result.add(item);
      }
    }
    return result;
  }

  void setSplitMode(DistributeSplitMode mode) {
    if (_splitMode == mode) {
      return;
    }
    _splitMode = mode;
    _prefsDirty = true;
    unawaited(_savePrefs());
    notifyListeners();
  }

  void setDispatchMode(DistributeDispatchMode mode) {
    if (_dispatchMode == mode) {
      return;
    }
    _dispatchMode = mode;
    _prefsDirty = true;
    unawaited(_savePrefs());
    notifyListeners();
  }

  void setPoolViewMode(DistributePoolViewMode mode) {
    if (_poolViewMode == mode) {
      return;
    }
    _poolViewMode = mode;
    _prefsDirty = true;
    unawaited(_savePrefs());
    notifyListeners();
  }

  void setDeleteAfterSend(bool value) {
    if (_deleteAfterSend == value) {
      return;
    }
    _deleteAfterSend = value;
    _prefsDirty = true;
    unawaited(_savePrefs());
    notifyListeners();
  }

  void toggleSortByName() {
    _sortByName = !_sortByName;
    if (_sortByName) {
      _sortAndReindex();
    }
    _prefsDirty = true;
    unawaited(_savePrefs());
    notifyListeners();
  }

  void sortNowByFileName() {
    _sortByName = true;
    _sortAndReindex();
    for (final entry in _deviceRecords.entries.toList()) {
      final sortedIds = [...entry.value.fileIds]..sort((a, b) {
          final fa = _fileById[a];
          final fb = _fileById[b];
          if (fa == null || fb == null) {
            return 0;
          }
          return compareNaturalFileName(fa.file.name, fb.file.name);
        });
      _deviceRecords[entry.key] = entry.value.copyWith(fileIds: sortedIds);
    }
    _prefsDirty = true;
    unawaited(_savePrefs());
    notifyListeners();
  }

  Future<void> addXFiles(Iterable<XFile> files) async {
    final converted = <CrossFile>[];
    for (final file in files) {
      final crossFile = await CrossFileConverters.convertXFile(file);
      converted.add(crossFile);
    }
    addCrossFiles(converted);
  }

  Future<void> addAndroidFileInfos(Iterable<android_channel.FileInfo> files) async {
    final converted = <CrossFile>[];
    for (final file in files) {
      final crossFile = await CrossFileConverters.convertFileInfo(file);
      converted.add(crossFile);
    }
    addCrossFiles(converted);
  }

  Future<void> addDirectory(String directoryPath) async {
    final newFiles = <CrossFile>[];
    final directoryName = p.basename(directoryPath);
    final sendIgnore = SendIgnore();
    await for (final entity in Directory(directoryPath).list(recursive: true)) {
      if (entity is File) {
        final innerRelative = p.relative(entity.path, from: directoryPath).replaceAll('\\', '/');
        final relative = '$directoryName/$innerRelative';
        if (sendIgnore.isIgnoreFile(p.basename(entity.path))) {
          sendIgnore.loadIgnoreContent(
            parentPath: innerRelative.contains('/') ? p.dirname(innerRelative) : null,
            ignoreContents: await entity.readAsLines(),
          );
          continue;
        } else if (sendIgnore.isIgnored(innerRelative)) {
          continue;
        }

        final metadata = await readFileMetadata(path: entity.path);
        newFiles.add(
          CrossFile(
            name: relative,
            fileType: relative.guessFileType(),
            size: entity.lengthSync(),
            thumbnail: null,
            asset: null,
            path: entity.path,
            bytes: null,
            lastModified: metadata?.modified,
            lastAccessed: metadata?.accessed,
          ),
        );
      }
    }
    addCrossFiles(newFiles);
  }

  Future<void> addAndroidDirectory(android_channel.PickDirectoryResult result) async {
    final basePath = ContentUriHelper.getPathFromTreeUri(result.directoryUri);
    if (basePath == null) {
      return;
    }
    final folderName = ContentUriHelper.getEntityNameFromPath(basePath);
    if (folderName == null) {
      return;
    }

    final newFiles = <CrossFile>[];
    for (final file in result.files) {
      final relative = ContentUriHelper.guessRelativePathFromPickedFileContentUri(
        folderContentUri: result.directoryUri,
        basePath: basePath,
        folderName: folderName,
        uri: file.uri,
      );
      if (relative == null) {
        continue;
      }
      newFiles.add(
        CrossFile(
          name: relative,
          fileType: file.name.guessFileType(),
          size: file.size,
          thumbnail: null,
          asset: null,
          path: file.uri,
          bytes: null,
          lastModified: file.lastModified,
          lastAccessed: null,
        ),
      );
    }
    addCrossFiles(newFiles);
  }

  void addCrossFiles(Iterable<CrossFile> files) {
    bool changed = false;
    for (final file in files) {
      final alreadyExists = file.path != null && _allFiles.any((item) => item.file.isSameFile(otherFile: file));
      if (alreadyExists) {
        continue;
      }
      final item = DistributeFileItem(
        id: _uuid.v4(),
        file: file,
        orderIndex: _allFiles.length + 1,
      );
      _allFiles.add(item);
      _fileById[item.id] = item;
      changed = true;
    }

    if (!changed) {
      return;
    }

    if (_sortByName) {
      _sortAndReindex();
    } else {
      _reindexOnly();
    }
    notifyListeners();
  }

  void toggleSelectPoolFile(String id) {
    if (_selectedPoolFileIds.contains(id)) {
      _selectedPoolFileIds.remove(id);
    } else {
      _selectedPoolFileIds.add(id);
    }
    notifyListeners();
  }

  void selectAllPoolFiles() {
    _selectedPoolFileIds
      ..clear()
      ..addAll(poolFiles.map((e) => e.id));
    notifyListeners();
  }

  void clearPoolSelection() {
    if (_selectedPoolFileIds.isEmpty) {
      return;
    }
    _selectedPoolFileIds.clear();
    notifyListeners();
  }

  void removeFile(String id) {
    if (_isDispatching) {
      return;
    }
    _allFiles.removeWhere((item) => item.id == id);
    _fileById.remove(id);
    _selectedPoolFileIds.remove(id);
    for (final entry in _deviceRecords.entries.toList()) {
      if (entry.value.fileIds.contains(id)) {
        _deviceRecords[entry.key] = entry.value.copyWith(
          fileIds: entry.value.fileIds.where((fid) => fid != id).toList(),
        );
      }
    }
    _reindexOnly();
    notifyListeners();
  }

  void removeSelectedPoolFiles() {
    if (_isDispatching) {
      return;
    }
    final toRemove = selectedPoolFileIds;
    if (toRemove.isEmpty) {
      return;
    }
    _allFiles.removeWhere((item) => toRemove.contains(item.id));
    for (final id in toRemove) {
      _fileById.remove(id);
    }
    _selectedPoolFileIds.removeAll(toRemove);
    _reindexOnly();
    notifyListeners();
  }

  void clearAllFiles() {
    if (_isDispatching) {
      return;
    }
    _allFiles.clear();
    _fileById.clear();
    _selectedPoolFileIds.clear();
    for (final entry in _deviceRecords.entries.toList()) {
      _deviceRecords[entry.key] = entry.value.copyWith(
        fileIds: const [],
        phase: DistributeDevicePhase.idle,
        clearStatusMessage: true,
      );
    }
    notifyListeners();
  }

  void toggleDeviceSelected(String fingerprint) {
    if (_excludedDeviceFingerprints.contains(fingerprint)) {
      _excludedDeviceFingerprints.remove(fingerprint);
    } else {
      _excludedDeviceFingerprints.add(fingerprint);
    }
    notifyListeners();
  }

  void includeDevice(String fingerprint) {
    if (_excludedDeviceFingerprints.remove(fingerprint)) {
      notifyListeners();
    }
  }

  void selectAllDevices(Iterable<Device> devices) {
    bool changed = false;
    for (final device in devices) {
      if (_excludedDeviceFingerprints.remove(device.fingerprint)) {
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
    }
  }

  void deselectAllDevices(Iterable<Device> devices) {
    bool changed = false;
    for (final device in devices) {
      if (_excludedDeviceFingerprints.add(device.fingerprint)) {
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
    }
  }

  void toggleDeviceExpanded(String fingerprint) {
    final current = getDeviceRecord(fingerprint);
    _deviceRecords[fingerprint] = current.copyWith(expanded: !current.expanded);
    notifyListeners();
  }

  void assignSelectedToDevice(String fingerprint) {
    if (_isDispatching || _activeSendingFingerprints.contains(fingerprint)) {
      return;
    }
    final selectedIds = selectedPoolFileIds;
    if (selectedIds.isEmpty) {
      return;
    }
    final orderedToAdd = poolFiles.where((item) => selectedIds.contains(item.id)).map((e) => e.id).toList();
    if (orderedToAdd.isEmpty) {
      return;
    }
    final current = getDeviceRecord(fingerprint);
    final merged = [...current.fileIds, ...orderedToAdd];
    _deviceRecords[fingerprint] = current.copyWith(
      fileIds: merged,
      phase: DistributeDevicePhase.idle,
      clearStatusMessage: true,
    );
    _selectedPoolFileIds.removeAll(orderedToAdd);
    _excludedDeviceFingerprints.remove(fingerprint);
    notifyListeners();
  }

  void returnDeviceFilesToPool(String fingerprint) {
    if (_isDispatching || _activeSendingFingerprints.contains(fingerprint)) {
      return;
    }
    final current = _deviceRecords[fingerprint];
    if (current == null || current.fileIds.isEmpty) {
      return;
    }
    _deviceRecords[fingerprint] = current.copyWith(
      fileIds: const [],
      phase: DistributeDevicePhase.idle,
      clearStatusMessage: true,
    );
    notifyListeners();
  }

  void removeFileFromDevice(String fingerprint, String fileId) {
    if (_isDispatching || _activeSendingFingerprints.contains(fingerprint)) {
      return;
    }
    final current = _deviceRecords[fingerprint];
    if (current == null || !current.fileIds.contains(fileId)) {
      return;
    }
    _deviceRecords[fingerprint] = current.copyWith(
      fileIds: current.fileIds.where((id) => id != fileId).toList(),
      phase: DistributeDevicePhase.idle,
      clearStatusMessage: true,
    );
    notifyListeners();
  }

  void resetAssignments() {
    if (_isDispatching) {
      return;
    }
    for (final entry in _deviceRecords.entries.toList()) {
      _deviceRecords[entry.key] = entry.value.copyWith(
        fileIds: const [],
        phase: DistributeDevicePhase.idle,
        clearStatusMessage: true,
      );
    }
    notifyListeners();
  }

  /// Automatically distributes files evenly across the [targetDevices].
  /// If unassigned files exist in the pool, only unassigned files are distributed.
  /// If the pool is empty (all files are already assigned), all files are re-distributed cleanly.
  void autoDistribute(List<Device> targetDevices) {
    if (_isDispatching || targetDevices.isEmpty || _allFiles.isEmpty) {
      return;
    }

    var filesToAssign = poolFiles;
    if (filesToAssign.isEmpty) {
      // Re-distribute all files cleanly when pool is empty
      for (final entry in _deviceRecords.entries.toList()) {
        _deviceRecords[entry.key] = entry.value.copyWith(
          fileIds: const [],
          phase: DistributeDevicePhase.idle,
          clearStatusMessage: true,
        );
      }
      filesToAssign = List<DistributeFileItem>.from(_allFiles);
    }

    final deviceCount = targetDevices.length;
    final buckets = List.generate(deviceCount, (_) => <String>[]);

    switch (_splitMode) {
      case DistributeSplitMode.contiguous:
        final baseCount = filesToAssign.length ~/ deviceCount;
        final remainder = filesToAssign.length % deviceCount;
        var cursor = 0;
        for (var i = 0; i < deviceCount; i++) {
          final count = baseCount + (i < remainder ? 1 : 0);
          for (var j = 0; j < count; j++) {
            buckets[i].add(filesToAssign[cursor++].id);
          }
        }
      case DistributeSplitMode.roundRobin:
        for (var i = 0; i < filesToAssign.length; i++) {
          buckets[i % deviceCount].add(filesToAssign[i].id);
        }
    }

    for (var i = 0; i < deviceCount; i++) {
      final fp = targetDevices[i].fingerprint;
      final current = getDeviceRecord(fp);
      _deviceRecords[fp] = current.copyWith(
        fileIds: [...current.fileIds, ...buckets[i]],
        phase: DistributeDevicePhase.idle,
        clearStatusMessage: true,
      );
    }

    _selectedPoolFileIds.clear();
    notifyListeners();
  }

  Future<void> sendToSingleDevice(Ref ref, Device device) async {
    final fp = device.fingerprint;
    if (_activeSendingFingerprints.contains(fp)) {
      return;
    }

    final assignedItems = getAssignedFiles(fp);
    final filesToSend = assignedItems.map((item) => item.file).toList();
    if (filesToSend.isEmpty) {
      return;
    }

    final shouldDeleteAfterSend = _deleteAfterSend;
    final itemIdsByPath = <String, List<String>>{};
    for (final item in assignedItems) {
      final path = item.file.path;
      if (path != null && path.isNotEmpty) {
        itemIdsByPath.putIfAbsent(path, () => []).add(item.id);
      }
    }

    _activeSendingFingerprints.add(fp);
    _canceledFingerprints.remove(fp);
    _setDeviceState(fp, DistributeDevicePhase.sending, clearMessage: true);

    final succeededPaths = <String>{};

    try {
      final existing = ref.read(sendProvider).values.firstWhereOrNull((s) => s.target.fingerprint == fp);
      if (existing != null) {
        ref.notifier(sendProvider).closeSession(existing.sessionId);
      }

      await ref
          .notifier(sendProvider)
          .startSession(
            target: device,
            files: filesToSend,
            background: true,
            onFileFinished: (path) {
              if (path != null && path.isNotEmpty) {
                succeededPaths.add(path);
              }
            },
          );

      var deletedCount = 0;
      var deleteFailedCount = 0;
      if (shouldDeleteAfterSend && succeededPaths.isNotEmpty) {
        final deletedItemIds = <String>{};
        for (final path in succeededPaths) {
          if (path.startsWith('content://')) {
            continue;
          }
          try {
            final localFile = File(path);
            if (await localFile.exists()) {
              await localFile.delete();
              deletedCount++;
              final ids = itemIdsByPath[path];
              if (ids != null) {
                deletedItemIds.addAll(ids);
              }
            }
          } catch (_) {
            deleteFailedCount++;
          }
        }
        if (deletedItemIds.isNotEmpty) {
          _removeFilesInternally(deletedItemIds);
        }
      }

      final String deleteSuffix;
      if (deletedCount > 0 && deleteFailedCount == 0) {
        deleteSuffix = ' · 已删本地 $deletedCount 个';
      } else if (deletedCount > 0 && deleteFailedCount > 0) {
        deleteSuffix = ' · 已删本地 $deletedCount 个，删失败 $deleteFailedCount 个';
      } else if (deleteFailedCount > 0) {
        deleteSuffix = ' · 删本地失败 $deleteFailedCount 个';
      } else {
        deleteSuffix = '';
      }

      final after = ref.read(sendProvider).values.firstWhereOrNull((s) => s.target.fingerprint == fp);
      if (after == null) {
        if (_canceledFingerprints.contains(fp)) {
          _setDeviceState(fp, DistributeDevicePhase.canceled, message: '已取消$deleteSuffix');
        } else {
          _setDeviceState(fp, DistributeDevicePhase.finished, message: '已完成 (${filesToSend.length} 个文件)$deleteSuffix');
        }
      } else {
        switch (after.status) {
          case SessionStatus.finished:
            _setDeviceState(fp, DistributeDevicePhase.finished, message: '已完成 (${filesToSend.length} 个文件)$deleteSuffix');
          case SessionStatus.declined:
            _setDeviceState(fp, DistributeDevicePhase.failed, message: '对方拒绝接收');
          case SessionStatus.recipientBusy:
            _setDeviceState(fp, DistributeDevicePhase.failed, message: '对方正忙');
          case SessionStatus.tooManyAttempts:
            _setDeviceState(fp, DistributeDevicePhase.failed, message: '请求次数过多');
          case SessionStatus.canceledBySender:
            _setDeviceState(fp, DistributeDevicePhase.canceled, message: '已取消$deleteSuffix');
          case SessionStatus.canceledByReceiver:
            _setDeviceState(fp, DistributeDevicePhase.canceled, message: '对方已取消$deleteSuffix');
          case SessionStatus.finishedWithErrors:
            final err = after.errorMessage;
            _setDeviceState(
              fp,
              DistributeDevicePhase.failed,
              message: err != null && err.isNotEmpty ? '发送出错: $err$deleteSuffix' : '部分文件发送失败$deleteSuffix',
            );
          case SessionStatus.waiting:
          case SessionStatus.sending:
            _setDeviceState(fp, DistributeDevicePhase.failed, message: '传输中断$deleteSuffix');
        }
      }
    } catch (e) {
      _setDeviceState(fp, DistributeDevicePhase.failed, message: '发送异常: $e');
    } finally {
      _activeSendingFingerprints.remove(fp);
      notifyListeners();
    }
  }

  Future<void> sendAll(Ref ref, List<Device> onlineDevices) async {
    if (_isDispatching) {
      return;
    }

    final targets = onlineDevices.where((d) => getAssignedFiles(d.fingerprint).isNotEmpty).toList();
    if (targets.isEmpty) {
      return;
    }

    _isDispatching = true;
    _cancelAllRequested = false;
    _canceledFingerprints.clear();

    for (final device in targets) {
      _setDeviceState(device.fingerprint, DistributeDevicePhase.queued, message: '排队等待发送...');
    }

    try {
      switch (_dispatchMode) {
        case DistributeDispatchMode.sequential:
          for (final device in targets) {
            if (_cancelAllRequested) {
              _setDeviceState(device.fingerprint, DistributeDevicePhase.canceled, message: '已取消');
              continue;
            }
            await sendToSingleDevice(ref, device);
          }
        case DistributeDispatchMode.parallel:
          await Future.wait([
            for (final device in targets) sendToSingleDevice(ref, device),
          ]);
      }
    } finally {
      _isDispatching = false;
      notifyListeners();
    }
  }

  void cancelDevice(Ref ref, String fingerprint) {
    _canceledFingerprints.add(fingerprint);
    final session = ref.read(sendProvider).values.firstWhereOrNull((s) => s.target.fingerprint == fingerprint);
    if (session != null) {
      ref.notifier(sendProvider).cancelSession(session.sessionId);
    }
    _setDeviceState(fingerprint, DistributeDevicePhase.canceled, message: '已取消');
  }

  void cancelAll(Ref ref, List<Device> onlineDevices) {
    _cancelAllRequested = true;
    for (final device in onlineDevices) {
      final fp = device.fingerprint;
      final record = _deviceRecords[fp];
      if (_activeSendingFingerprints.contains(fp) || record?.phase == DistributeDevicePhase.queued) {
        cancelDevice(ref, fp);
      }
    }
    notifyListeners();
  }

  void _setDeviceState(
    String fingerprint,
    DistributeDevicePhase phase, {
    String? message,
    bool clearMessage = false,
  }) {
    final current = getDeviceRecord(fingerprint);
    _deviceRecords[fingerprint] = current.copyWith(
      phase: phase,
      statusMessage: message,
      clearStatusMessage: clearMessage,
    );
    notifyListeners();
  }

  void _removeFilesInternally(Set<String> ids) {
    _allFiles.removeWhere((item) => ids.contains(item.id));
    for (final id in ids) {
      _fileById.remove(id);
    }
    _selectedPoolFileIds.removeAll(ids);
    for (final entry in _deviceRecords.entries.toList()) {
      if (entry.value.fileIds.any(ids.contains)) {
        _deviceRecords[entry.key] = entry.value.copyWith(
          fileIds: entry.value.fileIds.where((fid) => !ids.contains(fid)).toList(),
        );
      }
    }
    _reindexOnly();
  }

  void _sortAndReindex() {
    _allFiles.sort((a, b) => compareNaturalFileName(a.file.name, b.file.name));
    _reindexOnly();
  }

  void _reindexOnly() {
    for (var i = 0; i < _allFiles.length; i++) {
      final updated = _allFiles[i].copyWith(orderIndex: i + 1);
      _allFiles[i] = updated;
      _fileById[updated.id] = updated;
    }
  }
}
