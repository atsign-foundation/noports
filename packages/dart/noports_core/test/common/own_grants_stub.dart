import 'package:at_client/at_client.dart';
// ignore: implementation_imports
import 'package:at_client/src/client/local_secondary.dart';
import 'package:mocktail/mocktail.dart';

class _MockLocalSecondary extends Mock implements LocalSecondary {}

/// Makes the mock [atClient] an enrollment whose `ownGrants()` gives
/// [namespaces], in their order.
void stubOwnGrants(AtClient atClient, Map<String, dynamic> namespaces) =>
    stubOwnGrantsRead(
      atClient,
      () async => Enrollment()..namespace = namespaces,
    );

/// Makes the mock [atClient] an enrollment whose `ownGrants()` takes its
/// enrollment record from [read], each time it is asked.
void stubOwnGrantsRead(AtClient atClient, Future<Enrollment?> Function() read) {
  final local = _MockLocalSecondary();
  when(() => atClient.enrollmentId).thenReturn('e1');
  when(() => atClient.getLocalSecondary()).thenReturn(local);
  when(() => local.getEnrollmentDetails()).thenAnswer((_) => read());
}
