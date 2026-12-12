// The back button, for what Zeno draws over a screen (2026-12-11).
//
// Zeno's session host sits above the Navigator (zeno_session_host.dart), and
// back reaches the Navigator first: with Text Mode's panel or the mode
// selector up, it popped the screen underneath them - the very screen the
// panel promises to leave where it was. While a guard is mounted and
// [ZenoBackGuard.active], it asks the screen in front to hold its pop, the
// way PopScope does (a PopEntry on that route), and is told of the back
// press instead. It follows the screen in front as it changes.
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../zeno_session.dart';

class ZenoBackGuard extends StatefulWidget {
  const ZenoBackGuard({
    super.key,
    required this.session,
    required this.active,
    required this.onBack,
    required this.child,
  });

  final ZenoSession session;

  /// Whether back is held - only while what it guards is on screen.
  final bool active;

  /// Back was pressed, and the screen underneath stayed.
  final VoidCallback onBack;
  final Widget child;

  @override
  State<ZenoBackGuard> createState() => _ZenoBackGuardState();
}

class _ZenoBackGuardState extends State<ZenoBackGuard> {
  late final _HoldBack _entry = _HoldBack(() => widget.onBack());
  ModalRoute<dynamic>? _route;

  @override
  void initState() {
    super.initState();
    widget.session.screenChanged.addListener(_attach);
    _attach();
  }

  @override
  void didUpdateWidget(ZenoBackGuard old) {
    super.didUpdateWidget(old);
    if (!identical(old.session, widget.session)) {
      old.session.screenChanged.removeListener(_attach);
      widget.session.screenChanged.addListener(_attach);
    }
    _attach();
  }

  /// On the screen in front while active, and on nothing otherwise.
  void _attach() {
    final top = widget.session.routes.top;
    final route = widget.active && top is ModalRoute<dynamic> ? top : null;
    if (identical(route, _route)) return;
    _route?.unregisterPopEntry(_entry);
    _route = route;
    route?.registerPopEntry(_entry);
  }

  @override
  void dispose() {
    widget.session.screenChanged.removeListener(_attach);
    _route?.unregisterPopEntry(_entry);
    _entry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// "Don't pop - tell me": what PopScope(canPop: false) registers.
class _HoldBack extends PopEntry<Object?> {
  _HoldBack(this._onBack);

  final VoidCallback _onBack;
  final ValueNotifier<bool> _canPop = ValueNotifier(false);

  @override
  ValueListenable<bool> get canPopNotifier => _canPop;

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (!didPop) _onBack();
  }

  void dispose() => _canPop.dispose();
}
