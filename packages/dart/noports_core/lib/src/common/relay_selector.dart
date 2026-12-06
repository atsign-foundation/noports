import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/srvd.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/enrollment_grants.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show
        daemonSendRouting,
        deviceKeyNamespace,
        deviceSendMetadata,
        relayPeer,
        relaySendRouting,
        whyNotSent;
import 'package:noports_core/src/sshnp/models/sshnp_result.dart'
    show SshnpError;
import 'package:noports_core/src/common/relay_latency_checker.dart';

class RelaySelector with AtClientBindings {
  @override
  final AtSignLogger logger = AtSignLogger('RelaySelector');

  @override
  late final AtClient atClient;
  final String clientAtSign;
  final String sshnpdAtSign;
  final String device;

  late final String rvServerListUrl;

  /// Injectable latency measurer. Defaults to [RelayLatencyChecker.measureLatencies].
  /// Override in tests to avoid real TCP connections.
  @visibleForTesting
  final Future<Map<String, int>> Function(Map<String, dynamic>) latencyMeasurer;

  /// The relay namespaces each relay this selector asked listed in its
  /// discover answer, as [Srvd.namespacesFrom] reads them.
  final Map<Atsign, List<String>> advertisedNamespaces = {};

  /// This client's own grants, which [selectBestRelay] learns before it
  /// measures any relay.
  Map<String, String>? _grants;

  /// The relay namespace to request a session from [relay] in:
  /// [Srvd.sshnpNamespace] when its discover answer listed it and this
  /// client's own grants let it send and receive its relay messages there,
  /// else [Srvd.namespace]. Only for a relay [selectBestRelay] chose among.
  String namespaceFor(String relay) {
    final grants = _grants ??
        (throw StateError('namespaceFor needs selectBestRelay to have run'));
    final listed = advertisedNamespaces[relay.toAtsign()] ?? const <String>[];
    if (!listed.contains(Srvd.sshnpNamespace)) return Srvd.namespace;
    return _grantsCover(grants, Srvd.sshnpNamespace)
        ? Srvd.sshnpNamespace
        : Srvd.namespace;
  }

  /// Whether [grants] let this client send its port request and auth modes
  /// in relay namespace [namespace] and receive the relay's answers.
  bool _grantsCover(Map<String, String> grants, String namespace) {
    final bool covers = writesAll(
          grants,
          ['$device.request_ports.$namespace', '$device.auth_modes.$namespace'],
          atSign: clientAtSign.toAtsign(),
        ) &&
        readsAll(
          grants,
          ['session.$namespace', 'nack.session.$namespace'],
          atSign: clientAtSign.toAtsign(),
        );
    if (!covers) {
      logger.info(
        'Using ${Srvd.namespace}: this client\'s grants do not cover its relay'
        ' messages in $namespace',
      );
    }
    return covers;
  }

  RelaySelector({
    required this.atClient,
    required this.clientAtSign,
    required this.sshnpdAtSign,
    required this.device,
    required String rootDomain,
    this.latencyMeasurer = RelayLatencyChecker.measureLatencies,
  }) {
    final domain = rootDomain.startsWith('proxy:')
        ? rootDomain.replaceFirst('proxy:', '')
        : rootDomain;
    rvServerListUrl =
        'https://atsign-foundation.github.io/noports/$domain/standard_relays.json';
  }

  /// Selects the best RV atsign for a given connection.
  ///
  /// Measures latency from both the client and the daemon to all known RVs,
  /// then returns the atsign of the RV with the lowest combined average latency.
  ///
  /// If [rvAtSigns] is provided, it will select the best from that list.
  /// Otherwise, it will fetch the standard relays from [rvServerListUrl].
  ///
  /// [relayIpDiscoveryTimeout] bounds each individual RV's discover request/response
  /// round trip (see [requestRelayIpAddress]) — it is applied per RV, not to
  /// the whole IP-resolution phase, since all RVs are queried concurrently.
  /// A slow or unreachable RV only costs [relayIpDiscoveryTimeout]; it does not delay
  /// the others.
  ///
  /// [deviceLatencyTimeout] bounds how long to wait for the daemon to report
  /// its own latency measurements to the candidate RVs (see
  /// [fetchDeviceLatencies]). If it elapses, relay selection falls back to
  /// client-only latency.
  ///
  /// Learns this client's own grants first, and throws, measuring no relay,
  /// when they cannot be learnt.
  Future<String> selectBestRelay({
    List<Atsign>? rvAtSigns,
    Duration relayIpDiscoveryTimeout = const Duration(seconds: 10),
    Duration deviceLatencyTimeout = const Duration(seconds: 20),
  }) async {
    _grants ??=
        (await learnOwnGrants(atClient, program: 'client')).namespaces;

    List<Atsign> toCheck = [];

    if (rvAtSigns != null && rvAtSigns.isNotEmpty) {
      toCheck = rvAtSigns;
    } else {
      // fetch a list of available RVs from [rvServerListUrl]
      final standardRelaysRaw = await _fetchStandardRelays();
      final defaultRvList =
          standardRelaysRaw['standard_relays'] as Map<String, dynamic>;
      toCheck = defaultRvList.keys.map((s) => s.toAtsign()).toList();
    }
    logger.info('Checking latency for RVs: $toCheck');

    // fetch IP for each RV in parallel
    final rvIpMap = <String, Map<String, dynamic>>{};
    SshnpError? notSent;
    await Future.wait(
      toCheck.map((rv) async {
        try {
          final ipInfo = await requestRelayIpAddress(
            rv,
            timeout: relayIpDiscoveryTimeout,
          );
          rvIpMap[rv.toString()] = ipInfo;
        } catch (e) {
          if (e is SshnpError) notSent ??= e;
          logger.warning('Failed to get IP/Port for $rv: $e');
        }
      }),
    );

    if (rvIpMap.isEmpty) {
      throw notSent ?? StateError('No RV servers could be resolved');
    }

    logger.info(
      'Waiting up to ${deviceLatencyTimeout.inSeconds}s for device latency report...',
    );

    // Start device latency fetch concurrently while we measure the client
    // latency. The try/catch is in place before the `await` below ever runs,
    // so a rejection while the client probe is still in flight can't surface
    // as an unhandled async error. Errors (including a stalled/retrying
    // notify with no overall deadline — see fetchDeviceLatencies) collapse
    // to a null sentinel so relay selection can fall back to client-only
    // latency instead of hanging or dying.
    final Future<Map<String, int>?> deviceLatencyFuture = () async {
      try {
        return await fetchDeviceLatencies(
          rvIpMap,
          timeout: deviceLatencyTimeout,
        ).timeout(deviceLatencyTimeout);
      } catch (e) {
        logger.info('Device latency check failed: $e');
        return null;
      }
    }();

    final clientLatency = await latencyMeasurer(rvIpMap);
    logger.info('Fetched latencies for client -> RV: $clientLatency');

    final deviceLatency = await deviceLatencyFuture;

    if (deviceLatency == null) {
      logger.warning(
        'Device did not report relay latencies (older daemon?); '
        'selecting relay on client latency only',
      );
      return lowestLatency(clientLatency);
    }
    logger.info('Fetched latencies for device -> RV: $deviceLatency');

    return lowestAverageLatency(deviceLatency, clientLatency);
  }

  /// Fetches the RV servers map from [rvServerListUrl].
  /// Returns a map of RV atSign → list of IP/hostname strings.
  /// Throws if the URL is unreachable or returns a non-200 status.
  ///
  /// Expected format from the URL:
  /// ```json
  /// { "standard_relays": { "@rv_am": {...}, "@rv_eu": {...} } }
  /// ```
  Future<Map<String, dynamic>> _fetchStandardRelays() async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(rvServerListUrl));
      final response = await request.close();
      if (response.statusCode == 200) {
        final body = await response.transform(utf8.decoder).join();
        return jsonDecode(body) as Map<String, dynamic>;
      }
      throw StateError(
        'Unexpected status ${response.statusCode} fetching RV list',
      );
    } catch (e) {
      logger.warning('Failed to fetch RV list: $e');
      rethrow;
    } finally {
      client.close();
    }
  }

  /// [timeout] bounds the wait for a single `discover_response` notification
  /// from [rvAtSign] after the `discover_request` is sent. It is per-call, so
  /// callers querying multiple RVs concurrently should expect the slowest
  /// unreachable RV to take up to [timeout], not the sum across all RVs.
  @visibleForTesting
  Future<Map<String, dynamic>> requestRelayIpAddress(
    Atsign rvAtSign, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    Completer<Map<String, dynamic>> completer = Completer();

    // The srvd will respond with a key 'discover.sshrvd' sharedBy the srvd
    // e.g. @client:discover.sshrvd@rv_am
    String regex = 'discover_response\\.${Srvd.namespace}$rvAtSign';

    late StreamSubscription<AtNotification> subscription;
    subscription = subscribe(regex: regex, shouldDecrypt: true).listen((
      notification,
    ) {
      if (!completer.isCompleted &&
          notification.from == rvAtSign &&
          notification.value != null) {
        subscription.cancel();
        Object? discoverResponse;
        try {
          discoverResponse = jsonDecode(notification.value!);
        } on FormatException {
          discoverResponse = null;
        }
        if (discoverResponse is! Map<String, dynamic>) {
          completer.completeError(
            FormatException(
              'The discover answer from $rvAtSign is not a JSON object',
            ),
          );
          return;
        }
        final List<String>? listed = Srvd.namespacesFrom(
          discoverResponse.remove('namespaces'),
        );
        if (listed != null) advertisedNamespaces[rvAtSign] = listed;
        completer.complete(discoverResponse);
      }
    });

    final atKey = AtKey()
      ..key = 'discover_request'
      ..namespace = Srvd.namespace
      ..sharedBy = atClient.getCurrentAtSign()
      ..sharedWith = rvAtSign
      ..metadata = (Metadata()
        ..isPublic = false
        ..isEncrypted = true
        // NOTE: not namespace-aware, so at_client sends it in the relay
        // namespace rather than folding it into this client's own.
        ..namespaceAware = false);

    Map<String, dynamic> discoverItems = {
      'items': ['ipaddr', 'port', 'namespaces'],
    };
    final String? why;
    try {
      final routing = await relaySendRouting(
        atClient,
        relayAtSign: '$rvAtSign',
        relayNamespace: Srvd.namespace,
      );
      final NotificationResult sent = await notify(
        atKey,
        jsonEncode(discoverItems),
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
        ttln: Duration(seconds: 10),
        sealToNamespace: routing.sealToNamespace,
        cryptoProviderId: routing.cryptoProviderId,
      );
      why = whyNotSent(
        atClient,
        sent,
        what: 'its discover request',
        peer: relayPeer('$rvAtSign'),
      );
    } catch (e) {
      unawaited(subscription.cancel());
      rethrow;
    }
    if (why != null) {
      unawaited(subscription.cancel());
      throw SshnpError(why);
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        subscription.cancel();
        throw TimeoutException(
          'Timed out waiting for discover response from $rvAtSign',
        );
      },
    );
  }

  /// Sends [rvServers] to the device daemon and waits for it to respond with
  /// its measured latency to each RV. Uses this selector's own AtClientBindings
  /// directly, avoiding the need to create and initialize a full SshnpdChannel.
  @visibleForTesting
  Future<Map<String, int>> fetchDeviceLatencies(
    Map<String, dynamic> rvServers, {
    Duration timeout = const Duration(minutes: 1),
  }) async {
    final completer = Completer<Map<String, int>>();
    final regex = 'relay_latency_response.$device.${DefaultArgs.namespace}';

    late StreamSubscription<AtNotification> subscription;
    subscription = subscribe(regex: regex, shouldDecrypt: true).listen((
      notification,
    ) {
      if (notification.from == sshnpdAtSign && !completer.isCompleted) {
        try {
          final Map<String, dynamic> raw = jsonDecode(notification.value!);
          completer.complete(Map<String, int>.from(raw));
        } catch (e) {
          logger.warning('Failed to decode relay latencies from device: $e');
          logger.finer('Response from device: ${notification.value}');
          completer.completeError(
            FormatException(
              'Malformed latency check response from $sshnpdAtSign',
            ),
          );
        } finally {
          subscription.cancel();
        }
      }
    });

    final String? why;
    try {
      final routing = await daemonSendRouting(
        atClient,
        daemonAtSign: sshnpdAtSign,
        device: device,
      );
      final NotificationResult sent = await notify(
        AtKey()
          ..key = 'relay_latency_request'
          ..namespace = deviceKeyNamespace(device)
          ..sharedBy = clientAtSign
          ..sharedWith = sshnpdAtSign
          ..metadata = deviceSendMetadata(),
        jsonEncode(rvServers),
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
        ttln: Duration(minutes: 1),
        sealToNamespace: routing.sealToNamespace,
        cryptoProviderId: routing.cryptoProviderId,
      );
      why = whyNotSent(
        atClient,
        sent,
        what: 'its relay latency request',
        peer: 'Device "$device" on $sshnpdAtSign',
        device: device,
      );
    } catch (e) {
      unawaited(subscription.cancel());
      rethrow;
    }
    if (why != null) {
      unawaited(subscription.cancel());
      logger.warning(why);
      throw SshnpError(why);
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        subscription.cancel();
        throw TimeoutException(
          'Timeout waiting for relay latencies from device',
        );
      },
    );
  }

  /// Accepts two maps of RV atsigns to latency in milliseconds, and returns
  /// the atsign of the RV with the lowest combined average latency.
  @visibleForTesting
  Atsign lowestAverageLatency(
    Map<String, int> daemonLatencies,
    Map<String, int> clientLatencies,
  ) {
    String? bestRv;
    double bestAverage = double.infinity;

    for (final rv in daemonLatencies.keys) {
      final d = daemonLatencies[rv] ?? -1;
      final c = clientLatencies[rv] ?? -1;
      if (d == -1 || c == -1) continue; // skip unreachable RVs

      final average = (d + c) / 2;
      if (average < bestAverage) {
        bestAverage = average;
        bestRv = rv;
      }
    }

    if (bestRv == null) {
      throw StateError('No reachable RV found');
    }

    logger.info('Selecting fastest RV: $bestRv');
    return bestRv.toAtsign();
  }

  /// Accepts a map of RV atsigns to latency in milliseconds, and returns the
  /// atsign of the RV with the lowest latency. Used as a fallback when
  /// device latencies are unavailable (older daemon, timeout, malformed
  /// response).
  @visibleForTesting
  Atsign lowestLatency(Map<String, int> latencies) {
    String? bestRv;
    int bestLatency = -1;

    for (final entry in latencies.entries) {
      if (entry.value == -1) continue; // skip unreachable RVs
      if (bestRv == null || entry.value < bestLatency) {
        bestRv = entry.key;
        bestLatency = entry.value;
      }
    }

    if (bestRv == null) {
      throw StateError('No reachable RV found');
    }

    logger.info('Selecting fastest RV (client-only): $bestRv');
    return bestRv.toAtsign();
  }
}
