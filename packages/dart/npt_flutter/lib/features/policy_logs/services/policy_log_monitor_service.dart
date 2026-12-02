import 'dart:async';
import 'dart:convert';

import 'package:at_client_flutter/at_client_flutter.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:noports_core/npa.dart'
    show NPAAuthCheckRequest, NPAAuthCheckResponse, heartbeatDeviceName;
import 'package:npt_flutter/app.dart';

class PolicyLogEntry {
  final String timestamp;
  final Atsign? fromAtsign;
  final Atsign? toAtsign;
  final String type;
  final String deviceName;
  final String deviceGroup;
  final String allowedServices;
  final String? policyPayload;

  PolicyLogEntry({
    required this.timestamp,
    required this.fromAtsign,
    required this.toAtsign,
    required this.type,
    required this.deviceName,
    required this.deviceGroup,
    required this.allowedServices,
    this.policyPayload,
  });

  static final Set<(Atsign, String)> _loggedPayloadDevices = {};

  /// Logs, once for each daemon atSign and device, a heartbeat from [from]
  /// whose payload names [claimed], a device other than [device], the one its
  /// key names.
  static void _logPayloadDevice(String from, String? device, Object? claimed) {
    if (device == null || '${claimed ?? ''}'.toLowerCase() == device) return;
    if (!_loggedPayloadDevices.add((from.toAtsign(), device))) return;
    App.log(
      '[WARNING] A heartbeat from $from for device $device names device'
              ' "$claimed" in its payload; showing $device, as its key names'
          .loggable,
    );
  }

  /// Whether [notification] is a policy service's record of a decision,
  /// rather than a daemon's heartbeat.
  static bool isPolicyLog(AtNotification notification) =>
      notification.key.contains('logs.policy.sshnp');

  factory PolicyLogEntry.fromNotification(AtNotification notification) {
    final timestamp = DateTime.fromMillisecondsSinceEpoch(
      notification.epochMillis,
    );

    String deviceName = '';
    String deviceGroup = '';
    String allowedServices = '';
    String type = 'heartbeat';
    String? policyPayload;

    if (isPolicyLog(notification)) {
      type = 'policy request';
      policyPayload = notification.value;

      if (notification.value != null && notification.value!.isNotEmpty) {
        try {
          final Map<String, dynamic> data = jsonDecode(notification.value!);
          final payload = data['payload'] as Map<String, dynamic>;
          final request = NPAAuthCheckRequest.fromJson(
            AtRpcReq.fromJson(payload['request']).payload,
          );
          final response = NPAAuthCheckResponse.fromJson(
            AtRpcResp.fromJson(payload['response']).payload,
          );

          deviceName = request.daemonDeviceName;
          deviceGroup = request.daemonDeviceGroupName;
          var authStatus = response.authorized ? 'AUTHORIZED' : 'DENIED';
          final reason = response.message?.trim() ?? '';
          if (!response.authorized && reason.isNotEmpty) {
            authStatus = '$authStatus: $reason';
          }
          final permits = response.permitOpen.isEmpty
              ? ''
              : ' - Permit: ${response.permitOpen.join(', ')}';
          allowedServices =
              'Request: ${request.clientAtsign} → ${request.daemonAtsign} '
              '($authStatus$permits)';
        } catch (e) {
          App.log(
            '[ERROR] PolicyLogEntry.fromNotification: Failed to parse policy log payload: $e'
                .loggable,
          );
          allowedServices = 'Parse error: ${e.toString()}';
        }
      }
    } else {
      final String? keyDevice = heartbeatDeviceName(notification.key);
      deviceName = keyDevice ?? '';
      if (notification.value != null && notification.value!.isNotEmpty) {
        try {
          final Map<String, dynamic> data = jsonDecode(notification.value!);
          deviceName = keyDevice ?? data['devicename'] ?? 'unknown';
          _logPayloadDevice(notification.from, keyDevice, data['devicename']);
          deviceGroup = data['deviceGroupName'] ?? '';
          if (data['allowedServices'] != null &&
              data['allowedServices'] is List) {
            final List<String> services = List<String>.from(
              data['allowedServices'],
            );
            allowedServices = services.join(', ');
          }
        } catch (e) {
          App.log(
            '[ERROR] PolicyLogEntry.fromNotification: Failed to parse device log payload: $e'
                .loggable,
          );
          allowedServices = 'Parse error: ${e.toString()}';
        }
      }
    }

    return PolicyLogEntry(
      timestamp: timestamp.toString().substring(0, 19),
      fromAtsign: notification.from.toAtsign(),
      toAtsign: notification.to.toAtsign(),
      type: type,
      deviceName: deviceName,
      deviceGroup: deviceGroup,
      allowedServices: allowedServices,
      policyPayload: policyPayload,
    );
  }
}

class PolicyLogMonitorService {
  static PolicyLogMonitorService? _instance;
  final AtClient? _atClient;
  StreamSubscription<AtNotification>? _subscription;
  final StreamController<PolicyLogEntry> _logStreamController =
      StreamController<PolicyLogEntry>.broadcast();
  final List<PolicyLogEntry> _logs = [];
  bool _isMonitoring = false;

  static PolicyLogMonitorService getInstance() {
    return _instance ??= PolicyLogMonitorService._();
  }

  PolicyLogMonitorService._({AtClient? atClient}) : _atClient = atClient;

  /// A service of its own, monitoring through [atClient] instead of the
  /// current client.
  @visibleForTesting
  PolicyLogMonitorService.withAtClient(AtClient atClient)
    : this._(atClient: atClient);

  AtClient get _client => _atClient ?? AtClientManager.getInstance().atClient;

  Stream<PolicyLogEntry> get logStream => _logStreamController.stream;
  List<PolicyLogEntry> get logs => List.unmodifiable(_logs);
  bool get isMonitoring => _isMonitoring;

  Future<void> startMonitoring(List<String> deviceNames) async {
    if (_isMonitoring) {
      await stopMonitoring();
    }

    if (deviceNames.isEmpty) {
      return;
    }

    try {
      final AtClient atClient = _client;

      final deviceRegexParts = deviceNames
          .map((device) => '$device\\.devices\\.policy\\.sshnp')
          .toList();
      final deviceRegex = deviceRegexParts.isNotEmpty
          ? '(${deviceRegexParts.join('|')})'
          : '';
      const policyLogRegex = 'logs\\.policy\\.sshnp';

      final monitorRegex = deviceRegex.isNotEmpty
          ? '($deviceRegex|$policyLogRegex)'
          : policyLogRegex;

      var notificationService = atClient.notificationService;

      _subscription = notificationService
          .subscribe(regex: monitorRegex, shouldDecrypt: true)
          .listen(
            (notification) => _onNotification(notification, atClient),
            onError: (error) {
              App.log(
                '[ERROR] PolicyLogMonitorService.startMonitoring stream error: $error'
                    .loggable,
              );
              unawaited(stopMonitoring());
            },
            onDone: () {
              App.log(
                '[INFO] PolicyLogMonitorService.startMonitoring stream closed'
                    .loggable,
              );
              unawaited(stopMonitoring());
            },
          );

      _isMonitoring = true;
    } catch (error) {
      App.log(
        '[ERROR] PolicyLogMonitorService.startMonitoring failed: $error'
            .loggable,
      );
      _subscription?.cancel();
      _subscription = null;
      _isMonitoring = false;
    }
  }

  Future<void> startGlobalMonitoring() async {
    if (_isMonitoring) {
      await stopMonitoring();
    }

    try {
      final AtClient atClient = _client;

      const deviceRegex = r'[^:]*\.devices\.policy\.sshnp';
      const policyLogRegex = 'logs\\.policy\\.sshnp';

      const monitorRegex = '($deviceRegex|$policyLogRegex)';

      var notificationService = atClient.notificationService;

      _subscription = notificationService
          .subscribe(regex: monitorRegex, shouldDecrypt: true)
          .listen(
            (notification) => _onNotification(notification, atClient),
            onError: (error) {
              App.log(
                '[ERROR] PolicyLogMonitorService.startGlobalMonitoring stream error: $error'
                    .loggable,
              );
              unawaited(
                stopMonitoring(),
              ); // unawait so it tells analyzer that we're intentionally unawaiting
            },
            onDone: () {
              App.log(
                '[INFO] PolicyLogMonitorService.startGlobalMonitoring stream closed'
                    .loggable,
              );
              unawaited(
                stopMonitoring(),
              ); // unawait so it tells naalyzer that we're intentionally unawaiting
            },
          );

      _isMonitoring = true;
    } catch (error) {
      App.log(
        '[ERROR] PolicyLogMonitorService.startGlobalMonitoring failed: $error'
            .loggable,
      );
      _subscription?.cancel();
      _subscription = null;
      _isMonitoring = false;
    }
  }

  void _onNotification(AtNotification notification, AtClient atClient) {
    if (PolicyLogEntry.isPolicyLog(notification) &&
        !_isFromSelf(notification, atClient)) {
      App.log(
        '[WARNING] PolicyLogMonitorService ignored policy log'
                ' ${notification.key} from ${notification.from}'
            .loggable,
      );
      return;
    }
    final logEntry = PolicyLogEntry.fromNotification(notification);
    _logs.insert(0, logEntry);

    if (_logs.length > 100) {
      _logs.removeRange(100, _logs.length);
    }
    _logStreamController.add(logEntry);
  }

  bool _isFromSelf(AtNotification notification, AtClient atClient) {
    final self = atClient.getCurrentAtSign();
    return self != null && notification.from.toAtsign() == self.toAtsign();
  }

  Future<void> stopMonitoring() async {
    if (_subscription != null) {
      await _subscription!.cancel();
      _subscription = null;
    }
    _isMonitoring = false;
  }

  void clearLogs() {
    _logs.clear();
  }

  void addLog(PolicyLogEntry entry) {
    _logs.add(entry);
    _logStreamController.add(entry);
  }

  void dispose() {
    stopMonitoring();
    _logStreamController.close();
    _instance = null;
  }
}
