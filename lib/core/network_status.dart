import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';

enum NetworkTransport { none, mobile, wifi, ethernet, vpn, other }

class NetworkStatus {
  final NetworkTransport transport;
  final bool? metered;

  const NetworkStatus({required this.transport, this.metered});

  bool get online => transport != NetworkTransport.none;

  /// 无法取得系统计费信息时，移动网络按计费处理；其他网络不擅自阻断。
  bool get isMetered => metered ?? transport == NetworkTransport.mobile;

  bool get allowsUnmeteredAutoResume => online && !isMetered;
}

class NetworkStatusService {
  static const _channel = MethodChannel('app.inkfetch/native');
  final Connectivity _connectivity;
  final StreamController<NetworkStatus> _changes =
      StreamController<NetworkStatus>.broadcast();
  StreamSubscription<List<ConnectivityResult>>? _subscription;
  NetworkStatus _current = const NetworkStatus(
    transport: NetworkTransport.other,
  );
  int _generation = 0;

  NetworkStatusService({Connectivity? connectivity})
    : _connectivity = connectivity ?? Connectivity();

  NetworkStatus get current => _current;
  Stream<NetworkStatus> get changes => _changes.stream;

  Future<NetworkStatus> check() async {
    final generation = ++_generation;
    try {
      final results = await _connectivity.checkConnectivity();
      final next = await _map(results);
      if (generation != _generation) return _current;
      _publish(next);
      return next;
    } catch (_) {
      return _current;
    }
  }

  Future<void> start() async {
    await check();
    _subscription ??= _connectivity.onConnectivityChanged.listen((
      results,
    ) async {
      final generation = ++_generation;
      final next = await _map(results);
      if (generation == _generation) _publish(next);
    });
  }

  void _publish(NetworkStatus next) {
    if (next.transport == _current.transport &&
        next.metered == _current.metered) {
      return;
    }
    _current = next;
    if (!_changes.isClosed) _changes.add(next);
  }

  Future<NetworkStatus> _map(List<ConnectivityResult> results) async {
    if (results.isEmpty || results.contains(ConnectivityResult.none)) {
      if (results.length == 1 ||
          results.every((r) => r == ConnectivityResult.none)) {
        return const NetworkStatus(transport: NetworkTransport.none);
      }
    }
    NetworkTransport transport;
    if (results.contains(ConnectivityResult.ethernet)) {
      transport = NetworkTransport.ethernet;
    } else if (results.contains(ConnectivityResult.wifi)) {
      transport = NetworkTransport.wifi;
    } else if (results.contains(ConnectivityResult.mobile)) {
      transport = NetworkTransport.mobile;
    } else if (results.contains(ConnectivityResult.vpn)) {
      transport = NetworkTransport.vpn;
    } else {
      transport = NetworkTransport.other;
    }
    bool? metered;
    if (Platform.isAndroid) {
      try {
        metered = await _channel.invokeMethod<bool>('isMetered');
      } catch (_) {
        metered = null;
      }
    }
    return NetworkStatus(transport: transport, metered: metered);
  }

  Future<void> dispose() async {
    _generation++;
    await _subscription?.cancel();
    await _changes.close();
  }
}
