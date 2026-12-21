import 'package:flutter/widgets.dart';

import 'app/chaldea.dart';
import 'app/modules/home/bootstrap/startup_failed_page.dart';
import 'main.dart' show initializeChaldeaForHost;
import 'fgaa/settings_web.dart';
import 'fgaa/appearance.dart';
import 'fgaa/startup_metrics.dart';

/// Local Chaldea module inside the FGAA shell; the shell owns app updates/window.
Future<void> main() async {
  FgaaStartupMetrics.mark('flutter_main_start', once: true);
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final initSw = Stopwatch()..start();
    await initializeChaldeaForHost(storagePath: 'web');
    FgaaStartupMetrics.mark(
      'flutter_host_init_done',
      durationMs: initSw.elapsedMicroseconds / 1000.0,
      once: true,
    );
    installHostSettingsBridge();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      FgaaStartupMetrics.mark('flutter_first_frame', once: true);
    });
    runApp(
      ValueListenableBuilder(
        valueListenable: hostAppearance,
        builder: (context, appearance, _) => Chaldea(embedded: true, hostAppearance: appearance),
      ),
    );
  } catch (error, stack) {
    runApp(StartupFailedPage(error: error, stackTrace: stack, wrapApp: true));
  }
}
