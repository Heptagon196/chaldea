import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../generated/l10n.dart';
import '../models/userdata/remote_config.dart';

/// Controls for manual updates after the catalog has loaded. Skip keeps the
/// currently loaded dataset; bootstrap has its own offline-loading controls.
class HostDataUpdateBar extends StatefulWidget {
  const HostDataUpdateBar({
    super.key,
    required this.loading,
    required this.interrupt,
    required this.refresh,
    required this.changeSource,
  });
  final ValueListenable<bool> loading;
  final Future<void> Function() interrupt;
  final Future<void> Function() refresh;
  final Future<void> Function(bool mirror) changeSource;

  @override
  State<HostDataUpdateBar> createState() => _HostDataUpdateBarState();
}

class _HostDataUpdateBarState extends State<HostDataUpdateBar> {
  bool _paused = false;
  bool _acting = false;
  bool _error = false;
  int _generation = 0;

  void _loadingChanged() {
    if (widget.loading.value && mounted) {
      setState(() {
        _paused = false;
        _error = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    widget.loading.addListener(_loadingChanged);
  }

  @override
  void didUpdateWidget(HostDataUpdateBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loading != widget.loading) {
      oldWidget.loading.removeListener(_loadingChanged);
      widget.loading.addListener(_loadingChanged);
    }
  }

  @override
  void dispose() {
    widget.loading.removeListener(_loadingChanged);
    super.dispose();
  }

  Future<bool> _stop({required bool paused}) async {
    if (_acting) return false;
    _generation++;
    setState(() {
      _acting = true;
      _error = false;
    });
    try {
      await widget.interrupt();
      if (!mounted) return false;
      setState(() => _paused = paused);
      return true;
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = true;
          _paused = true;
        });
      }
      return false;
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  void _startRefresh() {
    final generation = ++_generation;
    setState(() {
      _paused = false;
      _error = false;
    });
    // Do not disable cancellation while the network is waiting.
    unawaited(
      widget.refresh().catchError((Object error) {
        if (mounted && generation == _generation) {
          setState(() {
            _error = true;
            _paused = true;
          });
        }
      }),
    );
  }

  Future<void> _refresh() async {
    if (await _stop(paused: true) && mounted) _startRefresh();
  }

  Future<void> _chooseSource() async {
    if (!await _stop(paused: true) || !mounted) return;
    setState(() => _acting = true);
    try {
      final source = await showDialog<bool>(
        context: context,
        builder: (context) => SimpleDialog(
          title: Text(S.current.download_source),
          children: [
            for (final mirror in [false, true])
              SimpleDialogOption(
                onPressed: () => Navigator.of(context).pop(mirror),
                child: Text(mirror ? HostsX.data.cn : HostsX.data.global),
              ),
          ],
        ),
      );
      if (source == null || !mounted) return;
      await widget.changeSource(source);
      if (mounted) _startRefresh();
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = true;
          _paused = true;
        });
      }
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.loading,
    builder: (context, loading, _) {
      if (!loading && !_paused && !_acting && !_error) return const SizedBox.shrink();
      return SizedBox(
        width: double.infinity,
        child: Material(
          color: Theme.of(context).colorScheme.surface,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              children: [
                Text(
                  _error
                      ? S.current.error
                      : _paused
                      ? S.current.download_cancelled
                      : S.current.downloading,
                ),
                TextButton(
                  onPressed: _acting || !loading ? null : () => _stop(paused: true),
                  child: Text(S.current.cancel),
                ),
                TextButton(onPressed: _acting ? null : _chooseSource, child: Text(S.current.download_source)),
                TextButton(onPressed: _acting ? null : _refresh, child: Text(S.current.refresh)),
                TextButton(onPressed: _acting ? null : () => _stop(paused: false), child: Text(S.current.skip)),
              ],
            ),
          ),
        ),
      );
    },
  );
}
