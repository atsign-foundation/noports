import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_utils/at_utils.dart' show AtUtils;
import 'package:meta/meta.dart';
import 'package:noports_core/src/commands/utils/enrolling_posture.dart';
import 'package:noports_core/src/common/post_quantum.dart';

/// What `at_activate conveyor --help` says the command does.
const String conveyorUsage =
    'Publishes the post-quantum keys NoPorts clients need at "sshnp" and'
    ' "sshrvd", or waits until this keyfile holds their private halves, then'
    ' sends those private halves to each other keyfile of the Atsign, granted'
    ' those namespaces, that asks for them while it runs. Its keyfile needs'
    ' read-write access to "sshnp" and "sshrvd". It runs until interrupted.';

/// How often `conveyor` asks the Atsign's other enrollments again for a
/// private half its keyfile does not hold. Only a test changes it.
@visibleForTesting
Duration conveyorAskInterval = const Duration(seconds: 60);

/// How long `conveyor` waits before it tries again to read its keyfile's
/// grants, when it could not reach the atDirectory or the atServer. Only a
/// test changes it.
@visibleForTesting
Duration conveyorGrantsRetryInterval = const Duration(seconds: 3);

/// Runs at_activate with [arguments] as [program] at [programVersion], and
/// answers its exit code: every command at [defaultEnrollingPosture] unless
/// `--posture` names another, every client it opens minting keys for, and
/// sealing to, the KEMs `--kems` names, else [PostQuantumOptions.defaultKems],
/// in a list that must hold [PostQuantumOptions.requiredKem], and
/// [conveyorCommand] beside at_activate's own commands.
///
/// [conveyor] stands in for [conveyorCommand], and [connections] are where
/// the run connects and keeps its stores, for a test.
Future<int> runAtActivate(
  List<String> arguments, {
  required String program,
  required String programVersion,
  @visibleForTesting AtActivateCommand? conveyor,
  @visibleForTesting AtActivateConnections? connections,
}) async => AtActivate.main(
  arguments,
  program: program,
  programVersion: programVersion,
  defaultPosture: defaultEnrollingPosture,
  defaultKems: PostQuantumOptions.defaultKems,
  requiredKem: PostQuantumOptions.requiredKem,
  commands: [conveyor ?? conveyorCommand()],
  connections: connections,
);

/// The command NoPorts adds to at_activate that conveys the private halves of
/// the keys NoPorts clients publish, stopping on [stopSignals], by default the
/// interrupt and termination signals. [opening] answers the opener it uses
/// from the one at_activate hands it, for a test.
AtActivateCommand conveyorCommand({
  Stream<ProcessSignal>? stopSignals,
  @visibleForTesting ClientOpener Function(ClientOpener open)? opening,
}) => AtActivateCommand.inRun(
  'conveyor',
  usage: conveyorUsage,
  run: (run) => _conveyor(
    run.args,
    opening?.call(run.open) ?? run.open,
    run.grantsHeld,
    stopSignals ?? _interruptOrTermination(),
  ),
);

/// Interrupt signals, and termination signals where the platform has them.
Stream<ProcessSignal> _interruptOrTermination() {
  final List<StreamSubscription<ProcessSignal>> watching = [];
  late final StreamController<ProcessSignal> signals;
  signals = StreamController<ProcessSignal>(
    onListen: () {
      for (final signal in [
        ProcessSignal.sigint,
        if (!Platform.isWindows) ProcessSignal.sigterm,
      ]) {
        watching.add(signal.watch().listen(signals.add));
      }
    },
    onCancel: () => Future.wait([for (final w in watching) w.cancel()]),
  );
  return signals.stream;
}

/// The name nskey privates go by in a secret store and in a request for them.
const String _nskeySecretPrefix = '__nskey.';

/// The namespace each client the conveyor opens starts up in.
const String _startUpNamespace = 'at_activate';

/// Runs `conveyor` on [command]'s keyfile, opened by [open], until
/// [stopSignals] gives a signal, during its start-up included, and answers
/// its exit code. It watches no signal until it has read the keyfile's pass
/// phrase, so a signal during that read ends the process.
///
/// It refuses, opening no client and writing nothing, unless [grantsHeld]
/// says the keyfile's enrollment may read and write
/// [clientPostQuantumNamespaces]. Otherwise it makes sure the
/// Atsign publishes a key in each, asks the Atsign's other enrollments every
/// [conveyorAskInterval] for a private half its keyfile does not hold, and
/// says on stdout what it minted, holds and waits for, when it is ready, and
/// each request it answers.
Future<int> _conveyor(
  ArgResults command,
  ClientOpener open,
  Future<({bool isPrimary, Map<String, String> namespaces})> Function()
  grantsHeld,
  Stream<ProcessSignal> stopSignals,
) async {
  final String only = AuthCliArgs.nameOf(defaultEnrollingPosture);
  if (command.wasParsed(AuthCliArgs.argNamePosture) &&
      command[AuthCliArgs.argNamePosture] != only) {
    throw ArgumentError(
      '--${AuthCliArgs.argNamePosture}: the conveyor runs at $only only',
    );
  }
  final IOSink out = stdout;
  final String atSign = AtUtils.fixAtSign(command[AuthCliArgs.argNameAtSign]);
  // NOTE: reading a pass phrase from standard input blocks the program, so
  // it is read before any signal is watched.
  await AuthCliArgs.passPhraseIn(command);
  final stopped = Completer<void>();
  final signals = stopSignals.listen((_) {
    if (!stopped.isCompleted) stopped.complete();
  });
  Future<T?> unlessStopped<T>(Future<T> work) =>
      Future.any([work, stopped.future.then((_) => null)]);
  try {
    final held = await _grantsWithin(
      AuthCliArgs.maxConnectAttemptsIn(command),
      grantsHeld,
      stopped,
    );
    if (held == null) return 0;
    final Map<String, String> grants = held.namespaces;
    if (!clientPostQuantumNamespaces.every(
      (namespace) => _readsAndWrites(grants, namespace, atSign),
    )) {
      stderr.writeln(
        'The conveyor needs read-write access to'
        ' ${clientPostQuantumNamespaces.map((n) => '"$n"').join(' and ')};'
        ' this keyfile\'s enrollment has'
        ' ${grants.entries.map((g) => '${g.key}:${g.value}').join(', ')}',
      );
      return 1;
    }

    final DateTime startedAt = DateTime.now().toUtc();
    final Future<AtClient> opening = open(
      waitForPqStartup: false,
      namespace: _startUpNamespace,
    );
    final AtClient? opened = await unlessStopped(opening);
    if (opened == null) return 0;
    final AtClient client = opened;
    if (client is! AtClientImpl || client.pqBootstrap == null) {
      throw StateError('the conveyor\'s client has no post-quantum start-up');
    }
    final sharing = client.pqBootstrap!.sharing;
    final previous = sharing.answerSecretRequests;
    sharing.answerSecretRequests = (request, requester) async {
      if (previous != null && !await previous(request, requester)) {
        return false;
      }
      final Object? want = request.payload['want'];
      final Object? prefix = request.payload['namePrefix'];
      final asked = sharing.secretStore
          .listSecrets(
            namespace: request.appNamespace,
            namePrefix: prefix is String ? prefix : null,
          )
          .where(
            (secret) =>
                secret.name.startsWith(_nskeySecretPrefix) &&
                (want is! List || want.contains(secret.name)),
          );
      if (asked.isNotEmpty) {
        out.writeln(
          'Enrollment ${request.fromEnrollmentId} asked for the private half'
          ' of $atSign\'s key at "${request.appNamespace}"',
        );
      }
      return true;
    };
    await unlessStopped(awaitStartupTail(client));
    if (stopped.isCompleted) return 0;

    final Set<String> waiting = {};
    for (final namespace in clientPostQuantumNamespaces) {
      final result = await unlessStopped(
        ensureReachableWithin(client, namespace),
      );
      if (result == null) return 0;
      if (!result.isReachable) {
        stderr.writeln(
          'The conveyor could not publish $atSign\'s post-quantum key at'
          ' "$namespace" (${result.outcome.name}'
          '${result.error == null ? '' : ': ${result.error}'})',
        );
        return 1;
      }
      if (!result.holdsPrivate) {
        waiting.add(namespace);
        out.writeln(
          'Waiting for "$namespace": this keyfile does not hold the private'
          ' half of $atSign\'s key there; run any NoPorts v6 client on the'
          ' keyfile that first ran v6',
        );
        continue;
      }
      final bool? minted = await unlessStopped(
        _publishedSince(client, atSign, namespace, startedAt),
      );
      if (minted == null) return 0;
      out.writeln(
        minted
            ? 'Minted $atSign\'s post-quantum key at "$namespace"'
            : 'This keyfile holds the private half of $atSign\'s post-quantum'
                  ' key at "$namespace"',
      );
    }
    if (stopped.isCompleted ||
        !await _untilHeld(client, waiting, stopped, unlessStopped)) {
      return 0;
    }

    out.writeln(
      'Ready: other keyfiles of $atSign can now start NoPorts v6; keep this'
      ' running until each has run v6 once, then press Ctrl-C',
    );
    await stopped.future;
    return 0;
  } finally {
    await signals.cancel();
  }
}

/// What [grantsHeld] answers, or null once [stopped] completes. A try that
/// could not reach the atDirectory or the atServer is made again after
/// [conveyorGrantsRetryInterval], [attempts] tries in all; the last try's
/// failure, and any other failure, is thrown.
Future<({bool isPrimary, Map<String, String> namespaces})?> _grantsWithin(
  int attempts,
  Future<({bool isPrimary, Map<String, String> namespaces})> Function()
  grantsHeld,
  Completer<void> stopped,
) async {
  for (var attempt = 1; ; attempt++) {
    try {
      return await Future.any([grantsHeld(), stopped.future.then((_) => null)]);
    } catch (e) {
      if (attempt >= attempts || !_unreachable(e)) rethrow;
      stderr.writeln(
        'Could not read this keyfile\'s grants (try'
        ' $attempt of $attempts); trying again in'
        ' ${conveyorGrantsRetryInterval.inSeconds} seconds: $e',
      );
    }
    final waited = Completer<void>();
    final timer = Timer(conveyorGrantsRetryInterval, waited.complete);
    await Future.any([waited.future, stopped.future]);
    timer.cancel();
    if (stopped.isCompleted) return null;
  }
}

bool _unreachable(Object failure) =>
    classifyConnectionFailure(failure)?.cause == AtConnectionCause.unreachable;

/// Whether [grants] let their holder read and write [namespace] of [atSign].
bool _readsAndWrites(
  Map<String, String> grants,
  String namespace,
  String atSign,
) {
  final access = grantCovering(grants, 'conveyor.$namespace$atSign')?.access;
  return access != null && access.contains('w');
}

/// Whether the key [atSign] publishes at [namespace] was minted at or after
/// [since], as one this client's own start-up minted is.
Future<bool> _publishedSince(
  AtClientImpl client,
  String atSign,
  String namespace,
  DateTime since,
) async {
  final published = await client.pqBootstrap!.ring.publishedAdvertisement(
    atSign,
    namespace,
  );
  return published != null && !published.createdAt.isBefore(since);
}

/// Waits until [client]'s keyfile holds the private half of the key at each
/// of [waiting], asking the Atsign's other enrollments for it now and every
/// [conveyorAskInterval]; false when [stopped] completes first, each wait
/// raced against it by [unlessStopped].
Future<bool> _untilHeld(
  AtClientImpl client,
  Set<String> waiting,
  Completer<void> stopped,
  Future<T?> Function<T>(Future<T> work) unlessStopped,
) async {
  final bootstrap = client.pqBootstrap!;
  var wake = Completer<void>();
  void wakeUp() {
    if (!wake.isCompleted) wake.complete();
  }

  final filed = bootstrap.filing?.privatesFiled.listen((_) => wakeUp());
  try {
    DateTime askAt = DateTime.now();
    while (waiting.isNotEmpty) {
      if (!DateTime.now().isBefore(askAt)) {
        for (final namespace in waiting) {
          if (stopped.isCompleted) return false;
          try {
            await unlessStopped(
              bootstrap.sharing.requestSecretsFromNamespace(
                namespace,
                namePrefix: _nskeySecretPrefix,
              ),
            );
          } catch (e) {
            stderr.writeln(
              'Could not ask for the private half of the key at'
              ' "$namespace"; asking again in'
              ' ${conveyorAskInterval.inSeconds} seconds: $e',
            );
          }
        }
        askAt = DateTime.now().add(conveyorAskInterval);
      }
      final timer = Timer(askAt.difference(DateTime.now()), wakeUp);
      await Future.any([wake.future, stopped.future]);
      timer.cancel();
      wake = Completer<void>();
      for (final namespace in [...waiting]) {
        final result = await unlessStopped(client.ensureReachable(namespace));
        if (result == null) return false;
        if (result.holdsPrivate) waiting.remove(namespace);
      }
    }
    return true;
  } finally {
    await filed?.cancel();
  }
}
