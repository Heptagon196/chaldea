import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/app/routes/root_delegate.dart';
import 'package:chaldea/fgaa/catalog_shell.dart';
import 'package:chaldea/fgaa/appearance.dart';
import 'package:chaldea/generated/l10n.dart';

void main() {
  tearDown(() => hostAppearance.value = null);
  testWidgets('Android catalog navigation uses a drawer at landscape widths', (tester) async {
    await S.load(const Locale('en'));
    hostAppearance.value = const HostAppearance(false, Colors.green, Colors.white, Colors.white, mobile: true);
    await tester.pumpWidget(MaterialApp(home: HostCatalogShell(root: RootAppRouterDelegate(), child: const SizedBox.expand(key: ValueKey('mobile-content')))));
    await tester.pumpAndSettle();
    expect(find.byType(Drawer), findsNothing);
    expect(tester.getSize(find.byKey(const ValueKey('mobile-content'))).width, 800);
    await tester.tap(find.byType(DrawerButton));
    await tester.pumpAndSettle();
    expect(find.byType(Drawer), findsOneWidget);
    expect(find.text(S.current.craft_essence), findsOneWidget);
  });
  testWidgets('catalog navigation stays accessible beside a nested modal route', (tester) async {
    await S.load(const Locale('en'));
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(home: HostCatalogShell(
      root: RootAppRouterDelegate(),
      child: Navigator(onGenerateRoute: (_) => MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Catalog content'))))),
    ));
    await tester.pumpAndSettle();
    for (final label in [S.current.servant, S.current.craft_essence, S.current.item, S.current.mystic_code, S.current.battle_simulation]) {
      expect(find.semantics.byLabel(label), findsOne);
    }
    semantics.dispose();
  });
  testWidgets('catalog uses its actual content dimensions without floating navigation padding', (tester) async {
    await S.load(const Locale('en'));
    double? padding;
    double? height;
    double? width;
    await tester.pumpWidget(MaterialApp(home: HostCatalogShell(
      root: RootAppRouterDelegate(),
      child: Builder(builder: (context) {
        padding = MediaQuery.paddingOf(context).bottom;
        height = MediaQuery.sizeOf(context).height;
        width = MediaQuery.sizeOf(context).width;
        return const SizedBox.expand(key: ValueKey('catalog-viewport'));
      }),
    )));
    expect(padding, 0);
    expect(width, 800 - 160 - 1);
    expect(tester.getSize(find.byKey(const ValueKey('catalog-viewport'))).width, width);
    expect(tester.getSize(find.byKey(const ValueKey('catalog-viewport'))).height, height);
  });

}
