import 'package:collection/collection.dart';
import 'package:file_selector/file_selector.dart' show openFiles;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/pages/progress_page.dart';
import 'package:localsend_app/pages/send_page.dart';
import 'package:localsend_app/provider/animation_provider.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/distribute_provider.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/file_transfer_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/scan_facade.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/util/device_type_ext.dart';
import 'package:localsend_app/util/favorites.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_app/util/native/open_file.dart';
import 'package:localsend_app/util/native/pick_directory_path.dart';
import 'package:localsend_app/widget/dialogs/address_input_dialog.dart';
import 'package:localsend_app/widget/file_thumbnail.dart';
import 'package:localsend_app/widget/rotating_widget.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/file_status.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

class DistributeTab extends StatefulWidget {
  const DistributeTab();

  @override
  State<DistributeTab> createState() => _DistributeTabState();
}

class _DistributeTabState extends State<DistributeTab> with Refena {
  bool _pickingFiles = false;

  @override
  void initState() {
    super.initState();
    ensureRef((ref) async {
      final devices = ref.read(nearbyDevicesProvider).devices;
      if (devices.isEmpty) {
        await ref.global.dispatchAsync(StartSmartScan());
      }
    });
  }

  Future<void> _pickFiles() async {
    if (_pickingFiles) {
      return;
    }
    setState(() => _pickingFiles = true);
    try {
      final notifier = ref.notifier(distributeProvider);
      if (defaultTargetPlatform == TargetPlatform.android) {
        final result = await android_channel.pickFilesAndroid();
        if (result != null && result.isNotEmpty) {
          await notifier.addAndroidFileInfos(result);
        }
      } else {
        final result = await openFiles();
        if (result.isNotEmpty) {
          await notifier.addXFiles(result);
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('选择文件失败: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _pickingFiles = false);
      }
    }
  }

  Future<void> _pickFolder() async {
    if (_pickingFiles) {
      return;
    }
    setState(() => _pickingFiles = true);
    try {
      final notifier = ref.notifier(distributeProvider);
      if (defaultTargetPlatform == TargetPlatform.android &&
          (ref.read(deviceInfoProvider).androidSdkInt ?? 0) >= android_channel.contentUriMinSdk) {
        final result = await android_channel.pickDirectoryAndroid();
        if (result != null) {
          await notifier.addAndroidDirectory(result);
        }
      } else {
        final dirPath = await pickDirectoryPath();
        if (dirPath != null) {
          await notifier.addDirectory(dirPath);
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('选择文件夹失败: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _pickingFiles = false);
      }
    }
  }

  Future<void> _addDeviceManually() async {
    final device = await showDialog<Device?>(
      context: context,
      builder: (_) => const AddressInputDialog(),
    );
    if (device != null && device.ip != null && device.ip!.isNotEmpty) {
      await ref.redux(nearbyDevicesProvider).dispatchAsync(RegisterDeviceAction(device));
      ref.notifier(distributeProvider).includeDevice(device.fingerprint);
    }
  }

  Future<void> _deepScanDevices() async {
    await ref.global.dispatchAsync(StartDeepSubnetScan());
  }

  Future<void> _refreshDevices() async {
    ref.redux(nearbyDevicesProvider).dispatch(ClearFoundDevicesAction());
    await ref.global.dispatchAsync(StartDeepSubnetScan());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final distribute = context.ref.watch(distributeProvider);
    final sendConcurrency = context.ref.watch(sendConcurrencyProvider);
    final nearbyState = context.ref.watch(nearbyDevicesProvider);
    final animations = context.ref.watch(animationProvider);

    final onlineDevices = nearbyState.allDevices.values.toList()
      ..sort((a, b) => a.alias.toLowerCase().compareTo(b.alias.toLowerCase()));
    final selectedOnlineDevices = onlineDevices.where((d) => distribute.isDeviceSelected(d.fingerprint)).toList();
    final readyDevices = onlineDevices.where((d) => distribute.getAssignedFiles(d.fingerprint).isNotEmpty).toList();
    final poolFiles = distribute.poolFiles;
    final selectedPoolIds = distribute.selectedPoolFileIds;
    final isScanning = nearbyState.runningFavoriteScan || nearbyState.runningIps.isNotEmpty;
    final scanning = isScanning && animations;

    return Column(
      children: [
        // Top Header & Toolbar
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    '文件分发',
                    style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      sendConcurrency == 1
                          ? '单线程顺序发送（并发=1）· 手机端开启「快速保存」可自动接收'
                          : '多线程并发发送（每台并发=$sendConcurrency）· 手机端开启「快速保存」可自动接收',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: distribute.isDispatching || _pickingFiles ? null : () async => await _pickFiles(),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('添加文件'),
                  ),
                  OutlinedButton.icon(
                    onPressed: distribute.isDispatching || _pickingFiles ? null : () async => await _pickFolder(),
                    icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                    label: const Text('添加文件夹'),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: distribute.isDispatching || selectedOnlineDevices.isEmpty || distribute.totalFileCount == 0
                        ? null
                        : () => distribute.autoDistribute(selectedOnlineDevices),
                    icon: const Icon(Icons.call_split, size: 18),
                    label: const Text('自动均分'),
                  ),
                  OutlinedButton.icon(
                    onPressed: distribute.isDispatching || distribute.assignedFileCount == 0 ? null : distribute.resetAssignments,
                    icon: const Icon(Icons.restart_alt, size: 18),
                    label: const Text('重置分配'),
                  ),
                  FilterChip(
                    selected: distribute.sortByName,
                    label: const Text('按文件名顺序'),
                    avatar: const Icon(Icons.sort_by_alpha, size: 16),
                    onSelected: distribute.isDispatching
                        ? null
                        : (_) {
                            if (distribute.sortByName) {
                              distribute.sortNowByFileName();
                            } else {
                              distribute.toggleSortByName();
                            }
                          },
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 16,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '均分方式：',
                        style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                      SegmentedButton<DistributeSplitMode>(
                        showSelectedIcon: false,
                        style: const ButtonStyle(visualDensity: VisualDensity.compact),
                        segments: const [
                          ButtonSegment(
                            value: DistributeSplitMode.contiguous,
                            label: Text('连续分段'),
                            tooltip: '例：手机A得01-03，手机B得04-06，单机序号连续',
                          ),
                          ButtonSegment(
                            value: DistributeSplitMode.roundRobin,
                            label: Text('轮询交替'),
                            tooltip: '例：手机A得01,04,07，手机B得02,05,08，交替分配',
                          ),
                        ],
                        selected: {distribute.splitMode},
                        onSelectionChanged: distribute.isDispatching ? null : (selection) => distribute.setSplitMode(selection.first),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '多机调度：',
                        style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                      SegmentedButton<DistributeDispatchMode>(
                        showSelectedIcon: false,
                        style: const ButtonStyle(visualDensity: VisualDensity.compact),
                        segments: const [
                          ButtonSegment(
                            value: DistributeDispatchMode.sequential,
                            label: Text('逐台排队'),
                            tooltip: '手机A全部发完再发手机B，最稳且不抢局域网带宽',
                          ),
                          ButtonSegment(
                            value: DistributeDispatchMode.parallel,
                            label: Text('多台同时'),
                            tooltip: '多台手机同时发送，每台手机内部按「传输线程」设置运行',
                          ),
                        ],
                        selected: {distribute.dispatchMode},
                        onSelectionChanged: distribute.isDispatching ? null : (selection) => distribute.setDispatchMode(selection.first),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '传输线程：',
                        style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                      SegmentedButton<int>(
                        showSelectedIcon: false,
                        style: const ButtonStyle(visualDensity: VisualDensity.compact),
                        segments: const [
                          ButtonSegment(
                            value: 1,
                            label: Text('单线程'),
                            tooltip: '并发=1，按顺序逐个传输（001 → 002 → 003）',
                          ),
                          ButtonSegment(
                            value: 2,
                            label: Text('2线程'),
                            tooltip: '并发=2，同时传输 2 个文件（原版默认）',
                          ),
                          ButtonSegment(
                            value: 4,
                            label: Text('4线程'),
                            tooltip: '并发=4，同时传输 4 个文件（适合大量小文件）',
                          ),
                        ],
                        selected: {sendConcurrency},
                        onSelectionChanged: distribute.isDispatching
                            ? null
                            : (selection) async => await ref.notifier(sendConcurrencyProvider).setConcurrency(selection.first),
                      ),
                    ],
                  ),
                  Tooltip(
                    message: '开启后，每个文件上传成功将自动删除本地原文件（发送失败、被拒或取消的文件不会删除）',
                    child: FilterChip(
                      selected: distribute.deleteAfterSend,
                      selectedColor: colorScheme.errorContainer,
                      checkmarkColor: colorScheme.onErrorContainer,
                      side: distribute.deleteAfterSend ? BorderSide(color: colorScheme.error) : null,
                      avatar: Icon(
                        distribute.deleteAfterSend ? Icons.delete_forever : Icons.delete_outline,
                        size: 16,
                        color: distribute.deleteAfterSend ? colorScheme.error : colorScheme.onSurfaceVariant,
                      ),
                      label: Text(
                        '发送后删除本地文件',
                        style: distribute.deleteAfterSend
                            ? TextStyle(color: colorScheme.onErrorContainer, fontWeight: FontWeight.w600)
                            : null,
                      ),
                      onSelected: distribute.isDispatching ? null : distribute.setDeleteAfterSend,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        // Main Split Content
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 720;
              final poolPanel = _FilePoolPanel(
                distribute: distribute,
                poolFiles: poolFiles,
                selectedPoolIds: selectedPoolIds,
                onPickFiles: _pickFiles,
              );
              final devicePanel = _DevicesPanel(
                distribute: distribute,
                onlineDevices: onlineDevices,
                selectedOnlineCount: selectedOnlineDevices.length,
                selectedPoolCount: selectedPoolIds.length,
                isScanning: isScanning,
                scanning: scanning,
                onDeepScan: _deepScanDevices,
                onRefresh: _refreshDevices,
                onAddManual: _addDeviceManually,
              );

              if (wide) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(flex: 13, child: poolPanel),
                    const VerticalDivider(width: 1),
                    Expanded(flex: 8, child: devicePanel),
                  ],
                );
              }

              return Column(
                children: [
                  Expanded(flex: 5, child: poolPanel),
                  const Divider(height: 1),
                  Expanded(flex: 5, child: devicePanel),
                ],
              );
            },
          ),
        ),
        // Bottom Status & Send All Bar
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          decoration: BoxDecoration(
            color: theme.cardColorWithElevation,
            border: Border(top: BorderSide(color: theme.dividerColor)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '${distribute.totalFileCount} 个文件 / ${onlineDevices.length} 台设备',
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '已分配 ${distribute.assignedFileCount} 个 · 待分配 ${distribute.pendingPoolCount} 个',
                      style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (distribute.isDispatching)
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: colorScheme.error,
                    foregroundColor: colorScheme.onError,
                  ),
                  onPressed: () => distribute.cancelAll(ref, onlineDevices),
                  icon: const Icon(Icons.stop, size: 18),
                  label: const Text('停止全部'),
                )
              else
                FilledButton.icon(
                  style: distribute.deleteAfterSend
                      ? FilledButton.styleFrom(
                          backgroundColor: colorScheme.error,
                          foregroundColor: colorScheme.onError,
                        )
                      : null,
                  onPressed: readyDevices.isEmpty ? null : () async => await distribute.sendAll(ref, onlineDevices),
                  icon: Icon(distribute.deleteAfterSend ? Icons.delete_sweep : Icons.send, size: 18),
                  label: Text(
                    readyDevices.isEmpty
                        ? (distribute.deleteAfterSend ? '发送全部并删原文件' : '发送全部')
                        : (distribute.deleteAfterSend ? '发送全部并删原文件 (${readyDevices.length} 台)' : '发送全部 (${readyDevices.length} 台)'),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FilePoolPanel extends StatelessWidget {
  final DistributeNotifier distribute;
  final List<DistributeFileItem> poolFiles;
  final Set<String> selectedPoolIds;
  final Future<void> Function() onPickFiles;

  const _FilePoolPanel({
    required this.distribute,
    required this.poolFiles,
    required this.selectedPoolIds,
    required this.onPickFiles,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '文件池',
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const Spacer(),
              SegmentedButton<DistributePoolViewMode>(
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                segments: const [
                  ButtonSegment(
                    value: DistributePoolViewMode.card,
                    icon: Icon(Icons.grid_view, size: 16),
                    label: Text('卡片'),
                    tooltip: '卡片网格视图',
                  ),
                  ButtonSegment(
                    value: DistributePoolViewMode.list,
                    icon: Icon(Icons.view_list, size: 16),
                    label: Text('列表'),
                    tooltip: '紧凑列表视图',
                  ),
                ],
                selected: {distribute.poolViewMode},
                onSelectionChanged: (selection) => distribute.setPoolViewMode(selection.first),
              ),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                decoration: BoxDecoration(
                  color: colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '待分配 ${poolFiles.length}',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colorScheme.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: poolFiles.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          distribute.totalFileCount == 0 ? Icons.upload_file_outlined : Icons.check_circle_outline,
                          size: 48,
                          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          distribute.totalFileCount == 0 ? '拖拽文件或文件夹到窗口，或点击上方「添加文件」' : '所有文件均已分配给设备',
                          style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant),
                          textAlign: TextAlign.center,
                        ),
                        if (distribute.totalFileCount == 0) ...[
                          const SizedBox(height: 12),
                          OutlinedButton.icon(
                            onPressed: () async => await onPickFiles(),
                            icon: const Icon(Icons.add),
                            label: const Text('选择文件'),
                          ),
                        ],
                      ],
                    ),
                  )
                : distribute.poolViewMode == DistributePoolViewMode.card
                ? GridView.builder(
                    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 190,
                      mainAxisSpacing: 10,
                      crossAxisSpacing: 10,
                      childAspectRatio: 1.05,
                    ),
                    itemCount: poolFiles.length,
                    itemBuilder: (context, index) {
                      final item = poolFiles[index];
                      final isSelected = selectedPoolIds.contains(item.id);
                      return _PoolFileCard(
                        item: item,
                        isSelected: isSelected,
                        disabled: distribute.isDispatching,
                        onTap: () => distribute.toggleSelectPoolFile(item.id),
                        onDoubleTap: () async {
                          final path = item.file.path;
                          if (path != null) {
                            await openFile(context, item.file.fileType, path);
                          }
                        },
                        onRemove: () => distribute.removeFile(item.id),
                      );
                    },
                  )
                : ListView.separated(
                    itemCount: poolFiles.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (context, index) {
                      final item = poolFiles[index];
                      final isSelected = selectedPoolIds.contains(item.id);
                      return _PoolFileListTile(
                        item: item,
                        isSelected: isSelected,
                        disabled: distribute.isDispatching,
                        onTap: () => distribute.toggleSelectPoolFile(item.id),
                        onDoubleTap: () async {
                          final path = item.file.path;
                          if (path != null) {
                            await openFile(context, item.file.fileType, path);
                          }
                        },
                        onRemove: () => distribute.removeFile(item.id),
                      );
                    },
                  ),
          ),
          const SizedBox(height: 8),
          const Divider(height: 1),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '已选 ${selectedPoolIds.length} 个',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
              TextButton(
                onPressed: poolFiles.isEmpty ? null : distribute.selectAllPoolFiles,
                child: const Text('全选'),
              ),
              TextButton(
                onPressed: selectedPoolIds.isEmpty ? null : distribute.clearPoolSelection,
                child: const Text('取消选择'),
              ),
              TextButton(
                onPressed: distribute.isDispatching || selectedPoolIds.isEmpty ? null : distribute.removeSelectedPoolFiles,
                child: const Text('移除选中'),
              ),
              TextButton(
                onPressed: distribute.isDispatching || distribute.totalFileCount == 0 ? null : distribute.clearAllFiles,
                child: const Text('清空文件'),
              ),
            ],
          ),
          Text(
            distribute.deleteAfterSend
                ? '单击选择 · 双击预览 · 拖拽添加 · 注意：已开启发送成功后自动删除本地原文件'
                : '单击选择 · 双击预览 · 拖拽添加 · 原文件保留',
            style: theme.textTheme.bodySmall?.copyWith(
              color: distribute.deleteAfterSend ? colorScheme.error : colorScheme.onSurfaceVariant,
              fontSize: 11,
              fontWeight: distribute.deleteAfterSend ? FontWeight.w600 : null,
            ),
          ),
        ],
      ),
    );
  }
}

class _PoolFileCard extends StatelessWidget {
  final DistributeFileItem item;
  final bool isSelected;
  final bool disabled;
  final VoidCallback onTap;
  final Future<void> Function() onDoubleTap;
  final VoidCallback onRemove;

  const _PoolFileCard({
    required this.item,
    required this.isSelected,
    required this.disabled,
    required this.onTap,
    required this.onDoubleTap,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final orderLabel = item.orderIndex.toString().padLeft(2, '0');

    return Material(
      color: isSelected ? colorScheme.primaryContainer.withValues(alpha: 0.25) : theme.cardColorWithElevation,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        onDoubleTap: () async => await onDoubleTap(),
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isSelected ? colorScheme.primary : theme.dividerColor,
              width: isSelected ? 1.8 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    orderLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  if (isSelected)
                    Icon(
                      Icons.check_box,
                      size: 16,
                      color: colorScheme.primary,
                    ),
                  const SizedBox(width: 4),
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: disabled ? null : onRemove,
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(
                        Icons.close,
                        size: 15,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 42,
                      height: 42,
                      child: FittedBox(
                        fit: BoxFit.contain,
                        child: SmartFileThumbnail.fromCrossFile(item.file),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      item.file.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              ),
              Text(
                item.file.size.asReadableFileSize,
                style: theme.textTheme.labelSmall?.copyWith(color: colorScheme.onSurfaceVariant),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PoolFileListTile extends StatelessWidget {
  final DistributeFileItem item;
  final bool isSelected;
  final bool disabled;
  final VoidCallback onTap;
  final Future<void> Function() onDoubleTap;
  final VoidCallback onRemove;

  const _PoolFileListTile({
    required this.item,
    required this.isSelected,
    required this.disabled,
    required this.onTap,
    required this.onDoubleTap,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final orderLabel = item.orderIndex.toString().padLeft(2, '0');

    return Material(
      color: isSelected ? colorScheme.primaryContainer.withValues(alpha: 0.25) : theme.cardColorWithElevation,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        onDoubleTap: () async => await onDoubleTap(),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: isSelected ? colorScheme.primary : theme.dividerColor,
              width: isSelected ? 1.6 : 1,
            ),
          ),
          child: Row(
            children: [
              Icon(
                isSelected ? Icons.check_box : Icons.check_box_outline_blank,
                size: 18,
                color: isSelected ? colorScheme.primary : colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 24,
                child: Text(
                  orderLabel,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: 32,
                height: 32,
                child: FittedBox(
                  fit: BoxFit.contain,
                  child: SmartFileThumbnail.fromCrossFile(item.file),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Tooltip(
                  message: item.file.path ?? item.file.name,
                  waitDuration: const Duration(milliseconds: 500),
                  child: Text(
                    item.file.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w500),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Text(
                item.file.size.asReadableFileSize,
                style: theme.textTheme.labelSmall?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              const SizedBox(width: 8),
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: disabled ? null : onRemove,
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    Icons.close,
                    size: 16,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DevicesPanel extends StatelessWidget {
  final DistributeNotifier distribute;
  final List<Device> onlineDevices;
  final int selectedOnlineCount;
  final int selectedPoolCount;
  final bool isScanning;
  final bool scanning;
  final Future<void> Function() onDeepScan;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onAddManual;

  const _DevicesPanel({
    required this.distribute,
    required this.onlineDevices,
    required this.selectedOnlineCount,
    required this.selectedPoolCount,
    required this.isScanning,
    required this.scanning,
    required this.onDeepScan,
    required this.onRefresh,
    required this.onAddManual,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final favorites = context.ref.watch(favoritesProvider);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 20, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '设备',
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(width: 8),
              Text(
                isScanning ? '${onlineDevices.length} 台在线 · 扫描中...' : '${onlineDevices.length} 台在线',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: isScanning ? colorScheme.primary : colorScheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              Tooltip(
                message: '保留已发现设备，强制跨网段深度 HTTP 扫描（自动适配 /22、/23、/24 等大网段）',
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  ),
                  onPressed: isScanning ? null : () async => await onDeepScan(),
                  icon: isScanning
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.radar, size: 16),
                  label: Text(isScanning ? '扫描中' : '深度全扫', style: const TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 2),
              Tooltip(
                message: '通过 IP 手动添加设备',
                child: IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: () async => await onAddManual(),
                  icon: const Icon(Icons.ads_click, size: 18),
                ),
              ),
              Tooltip(
                message: '清空离线设备并重新深度扫描',
                child: RotatingWidget(
                  duration: const Duration(seconds: 2),
                  spinning: scanning,
                  reverse: true,
                  child: IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () async => await onRefresh(),
                    icon: const Icon(Icons.sync, size: 18),
                  ),
                ),
              ),
            ],
          ),
          Row(
            children: [
              Text(
                '已选 $selectedOnlineCount / ${onlineDevices.length} 台',
                style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.primary, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                ),
                onPressed: distribute.isDispatching || onlineDevices.isEmpty || selectedOnlineCount == onlineDevices.length
                    ? null
                    : () => distribute.selectAllDevices(onlineDevices),
                child: const Text('全选'),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                ),
                onPressed: distribute.isDispatching || selectedOnlineCount == 0
                    ? null
                    : () => distribute.deselectAllDevices(onlineDevices),
                child: const Text('全部取消'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Expanded(
            child: onlineDevices.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.devices_other,
                            size: 40,
                            color: colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            '暂未发现附近设备\n请确保手机已打开 LocalSend 且在同一局域网，然后点击右上角刷新或手动输入 IP。',
                            style: theme.textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: onlineDevices.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final device = onlineDevices[index];
                      final favoriteEntry = favorites.findDevice(device);
                      return _DistributeDeviceCard(
                        device: device,
                        displayName: favoriteEntry?.alias ?? device.alias,
                        distribute: distribute,
                        selectedPoolCount: selectedPoolCount,
                      );
                    },
                  ),
          ),
          const SizedBox(height: 6),
          Text(
            '勾选参与自动均分 · 可单独「放入」或「单发」',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }
}

class _DistributeDeviceCard extends StatelessWidget {
  final Device device;
  final String displayName;
  final DistributeNotifier distribute;
  final int selectedPoolCount;

  const _DistributeDeviceCard({
    required this.device,
    required this.displayName,
    required this.distribute,
    required this.selectedPoolCount,
  });

  @override
  Widget build(BuildContext context) {
    final ref = context.ref;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final fp = device.fingerprint;
    final isSelected = distribute.isDeviceSelected(fp);
    final isSending = distribute.isDeviceSending(fp);
    final record = distribute.getDeviceRecord(fp);
    final assignedFiles = distribute.getAssignedFiles(fp);

    final SendSessionState? session = ref.watch(sendProvider).values.firstWhereOrNull((s) => s.target.fingerprint == fp);
    final transferNotifier = ref.watch(fileTransferProvider);

    double? liveProgress;
    String statusText;
    Color statusColor = colorScheme.onSurfaceVariant;

    if (session != null && (session.status == SessionStatus.waiting || session.status == SessionStatus.sending)) {
      if (session.hashedFileCount < session.files.length) {
        statusText = '计算校验 ${session.hashedFileCount}/${session.files.length}...';
        statusColor = colorScheme.primary;
        liveProgress = session.files.isEmpty ? 0 : session.hashedFileCount / session.files.length;
      } else if (session.status == SessionStatus.waiting) {
        statusText = '等待对方接收...';
        statusColor = colorScheme.primary;
      } else {
        final accepted = session.files.values.where((f) => f.token != null).toList();
        final totalBytes = accepted.fold<int>(0, (prev, f) => prev + f.file.size);
        final currBytes = accepted.fold<int>(
          0,
          (prev, f) => prev + (transferNotifier.getProgress(sessionId: session.sessionId, fileId: f.file.id) * f.file.size).round(),
        );
        final finishedCount = accepted.where((f) => transferNotifier.getStatus(sessionId: session.sessionId, fileId: f.file.id) == FileStatus.finished).length;
        final activeFile = accepted.firstWhereOrNull(
          (f) => transferNotifier.getStatus(sessionId: session.sessionId, fileId: f.file.id) == FileStatus.sending,
        );
        liveProgress = totalBytes == 0 ? 0 : (currBytes / totalBytes).clamp(0.0, 1.0);
        final percent = (liveProgress * 100).round();
        statusText = activeFile != null
            ? '发送中 ${finishedCount + 1}/${accepted.length} · ${activeFile.file.fileName} ($percent%)'
            : '发送中 $finishedCount/${accepted.length} ($percent%)';
        statusColor = colorScheme.primary;
      }
    } else {
      switch (record.phase) {
        case DistributeDevicePhase.queued:
          statusText = record.statusMessage ?? '排队等待发送...';
          statusColor = colorScheme.primary;
        case DistributeDevicePhase.sending:
          statusText = '准备发送中...';
          statusColor = colorScheme.primary;
        case DistributeDevicePhase.finished:
          statusText = record.statusMessage ?? '发送完成';
          statusColor = Colors.green;
        case DistributeDevicePhase.failed:
          statusText = record.statusMessage ?? '发送失败';
          statusColor = colorScheme.error;
        case DistributeDevicePhase.canceled:
          statusText = record.statusMessage ?? '已取消';
          statusColor = colorScheme.warning;
        case DistributeDevicePhase.idle:
          statusText = assignedFiles.isEmpty ? '等待分配' : '待发送 ${assignedFiles.length} 个文件';
      }
    }

    final busy = isSending || distribute.isDispatching;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.cardColorWithElevation,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isSending
              ? colorScheme.primary
              : isSelected
              ? colorScheme.primary.withValues(alpha: 0.45)
              : theme.dividerColor,
          width: isSending ? 1.6 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 24,
                height: 24,
                child: Checkbox(
                  value: isSelected,
                  onChanged: distribute.isDispatching ? null : (_) => distribute.toggleDeviceSelected(fp),
                ),
              ),
              const SizedBox(width: 6),
              Icon(device.deviceType.icon, size: 18, color: colorScheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayName,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      statusText,
                      style: theme.textTheme.bodySmall?.copyWith(color: statusColor, fontSize: 12),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '${assignedFiles.length} 个',
                style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              if (assignedFiles.isNotEmpty && !busy) ...[
                const SizedBox(width: 2),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => distribute.returnDeviceFilesToPool(fp),
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Icon(Icons.close, size: 15, color: colorScheme.onSurfaceVariant),
                  ),
                ),
              ],
            ],
          ),
          if (liveProgress != null) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(value: liveProgress, minHeight: 5),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: assignedFiles.isEmpty ? null : () => distribute.toggleDeviceExpanded(fp),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        record.expanded ? Icons.arrow_drop_down : Icons.arrow_right,
                        size: 18,
                        color: assignedFiles.isEmpty ? colorScheme.onSurfaceVariant.withValues(alpha: 0.4) : colorScheme.primary,
                      ),
                      Text(
                        '查看清单',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: assignedFiles.isEmpty ? colorScheme.onSurfaceVariant.withValues(alpha: 0.4) : colorScheme.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: assignedFiles.isEmpty || busy ? null : () => distribute.returnDeviceFilesToPool(fp),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Text(
                    '退回',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: assignedFiles.isEmpty || busy ? colorScheme.onSurfaceVariant.withValues(alpha: 0.4) : colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              if (session != null) ...[
                const SizedBox(width: 4),
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: () async {
                    if (session.status == SessionStatus.waiting) {
                      ref.notifier(sendProvider).setBackground(session.sessionId, false);
                      await context.push(
                        () => SendPage(showAppBar: true, closeSessionOnClose: false, sessionId: session.sessionId),
                        transition: RouterinoTransition.fade(),
                      );
                      if (ref.read(sendProvider)[session.sessionId]?.status == SessionStatus.waiting) {
                        ref.notifier(sendProvider).setBackground(session.sessionId, true);
                      }
                    } else {
                      ref.notifier(sendProvider).setBackground(session.sessionId, false);
                      await context.push(() => ProgressPage(showAppBar: true, closeSessionOnClose: false, sessionId: session.sessionId));
                      ref.notifier(sendProvider).setBackground(session.sessionId, true);
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Text(
                      '进度详情',
                      style: theme.textTheme.labelMedium?.copyWith(color: colorScheme.primary),
                    ),
                  ),
                ),
              ],
              const Spacer(),
              if (isSending)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: colorScheme.error,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                  onPressed: () => distribute.cancelDevice(ref, fp),
                  child: const Text('取消'),
                )
              else if (selectedPoolCount > 0 && !distribute.isDispatching)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                  onPressed: () => distribute.assignSelectedToDevice(fp),
                  child: Text('放入 $selectedPoolCount 个'),
                )
              else if (assignedFiles.isNotEmpty && !distribute.isDispatching)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                  onPressed: () async => await distribute.sendToSingleDevice(ref, device),
                  child: const Text('发送本台'),
                ),
            ],
          ),
          if (record.expanded && assignedFiles.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Divider(height: 1),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: assignedFiles.length,
                itemBuilder: (context, idx) {
                  final item = assignedFiles[idx];
                  final seq = (idx + 1).toString().padLeft(2, '0');
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Text(
                          seq,
                          style: theme.textTheme.labelSmall?.copyWith(color: colorScheme.onSurfaceVariant),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            item.file.name,
                            style: theme.textTheme.bodySmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          item.file.size.asReadableFileSize,
                          style: theme.textTheme.labelSmall?.copyWith(color: colorScheme.onSurfaceVariant),
                        ),
                        if (!busy) ...[
                          const SizedBox(width: 4),
                          InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => distribute.removeFileFromDevice(fp, item.id),
                            child: Icon(Icons.close, size: 14, color: colorScheme.onSurfaceVariant),
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}
