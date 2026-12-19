import 'dart:async';

import 'package:chaldea/fgaa/data_update_bar.dart';
import 'package:chaldea/generated/l10n.dart';
import 'package:chaldea/models/userdata/remote_config.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('pending update paints the entire catalog width in a column', (tester) async {
    await S.load(const Locale('en'));
    final loading = ValueNotifier(true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              HostDataUpdateBar(
                loading: loading,
                interrupt: () async {},
                refresh: () async {},
                changeSource: (_) async {},
              ),
            ],
          ),
        ),
      ),
    );
    final background = find.descendant(of: find.byType(HostDataUpdateBar), matching: find.byType(Material)).first;
    expect(tester.getRect(background).left, 0);
    expect(tester.getSize(background).width, tester.getSize(find.byType(Scaffold)).width);
    await tester.pumpWidget(const SizedBox());
    loading.dispose();
  });
  testWidgets('manual update can cancel, refresh a pending request and skip', (tester) async {
    await S.load(const Locale('en'));
    final loading = ValueNotifier(true);
    final pending = <Completer<void>>[];
    var stops = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HostDataUpdateBar(
            loading: loading,
            interrupt: () async {
              stops++;
              loading.value = false;
              for (final request in pending) {
                if (!request.isCompleted) request.complete();
              }
            },
            refresh: () {
              loading.value = true;
              final request = Completer<void>();
              pending.add(request);
              return request.future;
            },
            changeSource: (_) async {},
          ),
        ),
      ),
    );
    await tester.tap(find.text(S.current.cancel));
    await tester.pumpAndSettle();
    expect(stops, 1);
    expect(find.text(S.current.download_cancelled), findsOneWidget);
    // A new pull-to-refresh outside this bar must clear the paused label too.
    loading.value = true;
    await tester.pump();
    expect(find.text(S.current.downloading), findsOneWidget);
    loading.value = false;
    await tester.pump();
    expect(find.byType(TextButton), findsNothing);
    loading.value = true;
    await tester.pump();
    await tester.tap(find.text(S.current.refresh));
    await tester.pump();
    expect(loading.value, true);
    expect(pending.single.isCompleted, false);
    // The promise remains pending; elapsed time must not hide the controls.
    await tester.pump(const Duration(minutes: 2));
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, S.current.cancel)).onPressed, isNotNull);
    await tester.tap(find.text(S.current.skip));
    await tester.pumpAndSettle();
    expect(loading.value, false);
    expect(pending.single.isCompleted, true);
    expect(find.byType(TextButton), findsNothing);
    await tester.pumpWidget(const SizedBox());
    loading.dispose();
  });

  testWidgets('source selection cancels first and only restarts after saving', (tester) async {
    await S.load(const Locale('en'));
    final loading = ValueNotifier(true);
    final order = <String>[];
    final save = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HostDataUpdateBar(
            loading: loading,
            interrupt: () async {
              order.add('cancel');
              loading.value = false;
            },
            refresh: () async {
              order.add('refresh');
            },
            changeSource: (mirror) async {
              order.add('save:$mirror');
              await save.future;
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text(S.current.download_source));
    await tester.pumpAndSettle();
    expect(order, ['cancel']);
    await tester.tap(find.text(HostsX.data.cn));
    await tester.pumpAndSettle();
    expect(order, ['cancel', 'save:true']);
    save.complete();
    await tester.pumpAndSettle();
    expect(order, ['cancel', 'save:true', 'refresh']);
    await tester.pumpWidget(const SizedBox());
    loading.dispose();
  });

  testWidgets('dismissing source chooser stays paused and save failure does not start a request', (tester) async {
    await S.load(const Locale('en'));
    final loading = ValueNotifier(true);
    var refreshes = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HostDataUpdateBar(
            loading: loading,
            interrupt: () async {
              loading.value = false;
            },
            refresh: () async {
              refreshes++;
            },
            changeSource: (_) async {
              throw StateError('storage unavailable');
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text(S.current.download_source));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.byType(SimpleDialog))).pop();
    await tester.pumpAndSettle();
    expect(refreshes, 0);
    expect(find.text(S.current.download_cancelled), findsOneWidget);
    await tester.tap(find.text(S.current.download_source));
    await tester.pumpAndSettle();
    await tester.tap(find.text(HostsX.data.global));
    await tester.pumpAndSettle();
    expect(refreshes, 0);
    expect(find.text(S.current.error), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    loading.dispose();
  });
}
