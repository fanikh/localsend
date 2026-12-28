import 'dart:async';

import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/local_ip_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

List<String> _selectScanInterfaces(List<String> localIps, {int maxCount = 6}) {
  final filtered = localIps
      .where(
        (ip) =>
            !ip.startsWith('169.254.') &&
            !ip.startsWith('127.') &&
            !ip.startsWith('198.18.') &&
            !ip.startsWith('198.19.'),
      )
      .toList();

  final candidates = List<String>.from(filtered.isNotEmpty ? filtered : localIps);
  candidates.sort((a, b) => _lanPriority(b).compareTo(_lanPriority(a)));
  return candidates.take(maxCount).toList();
}

int _lanPriority(String ip) {
  if (ip.startsWith('192.168.')) {
    return 3;
  }
  if (ip.startsWith('10.')) {
    return 2;
  }
  if (ip.startsWith('172.')) {
    final parts = ip.split('.');
    if (parts.length >= 2) {
      final second = int.tryParse(parts[1]) ?? -1;
      if (second >= 16 && second <= 31) {
        return 2;
      }
    }
  }
  return 1;
}

/// Discovers devices via multicast, favorite probes, and active HTTP subnet scanning.
/// Refreshes local IPs first (important on Windows when switching networks) and
/// skips link-local/proxy-fake interfaces so the real LAN (including /22-/21 subnets) is always scanned.
class StartSmartScan extends AsyncGlobalAction {
  /// Maximum number of interfaces to scan.
  /// If there are more interfaces, the first ones will be used or the user needs to select one.
  static const maxInterfaces = 6;

  @override
  Future<void> reduce() async {
    await ref.redux(localIpProvider).dispatchAsync(FetchLocalIpAction());
    final favorites = ref.read(favoritesProvider);
    final settings = ref.read(settingsProvider);
    final networkInterfaces = _selectScanInterfaces(ref.read(localIpProvider).localIps, maxCount: maxInterfaces);

    await Future.wait<void>([
      ref
          .redux(nearbyDevicesProvider)
          .dispatchAsync(
            StartStagedScan(
              favorites: favorites,
              interfaces: networkInterfaces,
              port: settings.port,
              https: settings.https,
              grace: const Duration(seconds: 1),
            ),
          ),
      for (final subnet in networkInterfaces)
        ref
            .redux(nearbyDevicesProvider)
            .dispatchAsync(
              StartLegacyScan(
                port: settings.port,
                localIp: subnet,
                https: settings.https,
              ),
            ),
    ]);
  }
}

/// Deep full-subnet HTTP scan without clearing already discovered devices.
/// Proactively probes all hosts in the real OS subnet (/24, /23, /22, /21) even
/// when multicast drops packets or inbound firewall blocks multicast replies.
class StartDeepSubnetScan extends AsyncGlobalAction {
  @override
  Future<void> reduce() async {
    await ref.redux(localIpProvider).dispatchAsync(FetchLocalIpAction());
    final favorites = ref.read(favoritesProvider);
    final settings = ref.read(settingsProvider);
    final networkInterfaces = _selectScanInterfaces(ref.read(localIpProvider).localIps, maxCount: StartSmartScan.maxInterfaces);

    ref.redux(nearbyDevicesProvider).dispatch(StartMulticastScan());

    await Future.wait<void>([
      ref
          .redux(nearbyDevicesProvider)
          .dispatchAsync(
            StartStagedScan(
              favorites: favorites,
              interfaces: networkInterfaces,
              port: settings.port,
              https: settings.https,
              grace: const Duration(seconds: 1),
            ),
          ),
      for (final subnet in networkInterfaces)
        ref
            .redux(nearbyDevicesProvider)
            .dispatchAsync(
              StartLegacyScan(
                port: settings.port,
                localIp: subnet,
                https: settings.https,
              ),
            ),
    ]);
  }
}

/// HTTP based discovery on a fixed set of subnets.
class StartLegacySubnetScan extends AsyncGlobalAction {
  final List<String> subnets;

  StartLegacySubnetScan({
    required this.subnets,
  });

  @override
  Future<void> reduce() async {
    final settings = ref.read(settingsProvider);
    final port = settings.port;
    final https = settings.https;

    // send announcement in parallel
    ref.redux(nearbyDevicesProvider).dispatch(StartMulticastScan());

    await Future.wait<void>([
      for (final subnet in subnets) ref.redux(nearbyDevicesProvider).dispatchAsync(StartLegacyScan(port: port, localIp: subnet, https: https)),
    ]);
  }
}
