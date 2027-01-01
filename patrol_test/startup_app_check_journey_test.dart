import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:patrol/patrol.dart';
import 'package:threed_print_cost_calculator/main.dart' as app;

// Boots the real production entry point so the post-first-frame startup tasks
// (Firebase App Check activation, analytics collection) actually run. The other
// journeys use IntegrationTestHarness and never execute main.dart's startup.
//
// Startup tasks swallow their errors and report them through FlutterError, so a
// green app is not proof of success. Fail on any error reported by those tasks.
void main() {
  patrolTest('real app startup reports no post-first-frame startup errors', (
    $,
  ) async {
    final reported = <FlutterErrorDetails>[];
    final previousOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      reported.add(details);
      previousOnError?.call(details);
    };
    addTearDown(() => FlutterError.onError = previousOnError);

    await app.main();

    // Post-frame tasks run after the first frame and their channel replies
    // arrive asynchronously, so keep pumping for a few seconds.
    for (var i = 0; i < 12; i++) {
      await $.pump(const Duration(milliseconds: 500));
    }

    final startupErrors = reported
        .where((details) => details.library == 'postFirstFrameStartupTasks')
        .map((details) => details.exceptionAsString())
        .toList();

    expect(
      startupErrors,
      isEmpty,
      reason: 'Post-first-frame startup tasks reported errors: $startupErrors',
    );
  });
}
