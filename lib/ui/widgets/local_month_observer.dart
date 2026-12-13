import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Follows local calendar boundaries without resetting a month under review.
class LocalMonthObserver with WidgetsBindingObserver {
  LocalMonthObserver(this.clock, this.onChange) {
    WidgetsBinding.instance.addObserver(this);
    _schedule(clock().toLocal());
  }

  final DateTime Function() clock;
  final void Function(DateTime previous, DateTime current) onChange;
  late DateTime _current;
  Timer? _timer;

  void _schedule(DateTime now) {
    _timer?.cancel();
    _current = DateTime(now.year, now.month);
    final next = DateTime(now.year, now.month + 1);
    _timer = Timer(next.difference(now), _refresh);
  }

  void _refresh() {
    final previous = _current;
    _schedule(clock().toLocal());
    if (_current != previous) onChange(previous, _current);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refresh();
    } else {
      _timer?.cancel();
    }
  }

  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
  }
}
