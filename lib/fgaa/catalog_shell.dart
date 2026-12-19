import 'package:flutter/material.dart';

import '../app/routes/root_delegate.dart';
import '../app/routes/routes.dart';
import '../generated/l10n.dart';
import '../app/tools/gamedata_loader.dart';
import '../models/models.dart';
import 'data_update_bar.dart';
import 'appearance.dart';

/// The host owns application navigation; this index only switches catalog roots.
class HostCatalogShell extends StatefulWidget {
  const HostCatalogShell({super.key, required this.root, required this.child});
  final RootAppRouterDelegate root;
  final Widget child;

  @override
  State<HostCatalogShell> createState() => _HostCatalogShellState();
}

class _HostCatalogShellState extends State<HostCatalogShell> {
  int selected = 0;
  final scaffold = GlobalKey<ScaffoldState>();

  @override
  Widget build(BuildContext context) {
    final entries = [
      (S.current.servant, Icons.person_outline, Routes.servants),
      (S.current.craft_essence, Icons.style_outlined, Routes.craftEssences),
      (S.current.item, Icons.inventory_2_outlined, Routes.items),
      (S.current.mystic_code, Icons.checkroom_outlined, Routes.mysticCodes),
      (S.current.battle_simulation, Icons.science_outlined, Routes.laplace),
    ];
    final theme = Theme.of(context);
    final updateBar = HostDataUpdateBar(
              loading: GameDataLoader.instance.busy,
              interrupt: GameDataLoader.instance.interrupt,
              refresh: () async { await GameDataLoader.instance.reloadAndUpdate(); },
              changeSource: (mirror) async {
                final previous = db.settings.network.proxy.data;
                db.settings.network.proxy.data = mirror;
                try {
                  await db.saveSettings(rethrowErrors: true);
                } catch (_) {
                  db.settings.network.proxy.data = previous;
                  rethrow;
                }
              },
            );
    final navigation = ListView.separated(
            padding: const EdgeInsets.all(12),
            itemCount: entries.length,
            separatorBuilder: (_, _) => const SizedBox(height: 4),
            itemBuilder: (context, index) {
              final entry = entries[index];
              final active = selected == index;
              return Semantics(
                selected: active,
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    alignment: Alignment.centerLeft,
                    minimumSize: const Size.fromHeight(48),
                    foregroundColor: active ? theme.colorScheme.onPrimary : theme.colorScheme.onSurface,
                    backgroundColor: active ? theme.colorScheme.primary : Colors.transparent,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                  ),
                  onPressed: () {
                    final router = widget.root.appState.activeRouter;
                    router.popAll();
                    // The embedded home is the servant list, not Chaldea's standalone gallery.
                    if (index != 0) router.push(url: entry.$3, detail: false);
                    setState(() => selected = index);
                    scaffold.currentState?.closeDrawer();
                  },
                  icon: Icon(entry.$2, size: 18),
                  label: Text(entry.$1),
                ),
              );
            },
          );
      // Nested ModalRoutes block earlier semantics in their container. Isolate the
      // content navigator so its route semantics cannot hide the catalog index.
    final content = LayoutBuilder(builder: (context, constraints) {
        // AppShell sizes its master/detail panes using MediaQuery. The host
        // category rail has already consumed width outside this subtree.
        final localMedia = MediaQuery.of(context);
        return MediaQuery(
          data: localMedia.copyWith(size: constraints.biggest),
          child: Semantics(container: true, explicitChildNodes: true, child: widget.child),
        );
      });
    return ValueListenableBuilder<HostAppearance?>(
      valueListenable: hostAppearance,
      builder: (context, appearance, _) {
        if (appearance?.mobile == true) {
          return Scaffold(
            key: scaffold,
            appBar: AppBar(title: Text(entries[selected].$1)),
            drawer: Drawer(child: SafeArea(child: navigation)),
            body: Column(children: [updateBar, Expanded(child: content)]),
          );
        }
        return Column(children: [updateBar, Expanded(child: Row(children: [
          SizedBox(width: MediaQuery.sizeOf(context).width < 600 ? 112 : 160, child: navigation),
          VerticalDivider(width: 1, thickness: 1, color: theme.dividerColor),
          Expanded(child: content),
        ]))]);
      },
    );
  }
}
