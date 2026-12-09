import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import 'chat_cards.dart';

class ChatHistoryList extends ListView {
  ChatHistoryList({
    super.key,
    required ChatScrollController controller,
    required this.composerInset,
    required super.childrenDelegate,
  }) : _controller = controller,
       super.custom(
         controller: controller,
         reverse: true,
         padding: EdgeInsets.fromLTRB(18, 16, 18, 12 + composerInset),
       );

  final ChatScrollController _controller;
  final double composerInset;

  @override
  Widget buildChildLayout(BuildContext context) {
    _controller._composerInset = composerInset;
    return _ChatHistorySliver(
      delegate: childrenDelegate,
      controller: _controller,
    );
  }
}

/// Keeps an existing card in place as other parts of the chat turn change size.
class ChatScrollController extends ScrollController {
  ({RenderBox box, double distance, double viewportHeight})? _anchor;
  double _composerInset = 0;

  void holdReadingPosition(BuildContext? listContext, Set<int> changingIds) {
    if (listContext is! Element || !hasClients) return;
    (RenderBox, int, double)? best;
    void visit(Element element) {
      final widget = element.widget;
      final priority = switch (widget) {
        ChatActionCard(:final action) =>
          changingIds.contains(action.id) ? 1 : 2,
        Padding(key: ValueKey<int>()) => 0,
        _ => -1,
      };
      final box = priority >= 0 ? element.findRenderObject() : null;
      if (box is RenderBox && box.attached && box.hasSize) {
        final viewport = RenderAbstractViewport.maybeOf(box);
        if (viewport is RenderViewport && viewport.hasSize) {
          final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
          if (top < viewport.size.height && top + box.size.height > 0) {
            // Prefer the lowest unchanged card with a visible top edge.
            final rank = top >= 0 ? priority + 3 : priority;
            final current = best;
            if (current == null ||
                rank > current.$2 ||
                (rank == current.$2 && top > current.$3)) {
              best = (box, rank, top);
            }
          }
        }
      }
      if (widget is! ChatActionCard) element.visitChildren(visit);
    }

    listContext.visitChildren(visit);
    if (best case (final box, _, _)) {
      final child = _sliverChildOf(box);
      final sliver = child.parent;
      if (sliver is _RenderChatHistory) {
        final distance = sliver.distanceTo(box, child);
        if (distance == null) return;
        _anchor = (
          box: box,
          distance: distance,
          viewportHeight: sliver.constraints.viewportMainAxisExtent,
        );
      }
    }
  }

  void releaseReadingPosition() => _anchor = null;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _ChatScrollPosition(
    physics: physics,
    context: context,
    oldPosition: oldPosition,
    composerInset: () => _composerInset,
  );
}

RenderBox _sliverChildOf(RenderBox box) {
  var parent = box.parent;
  while (parent is RenderBox) {
    box = parent;
    parent = box.parent;
  }
  return box;
}

class _ChatHistorySliver extends SliverList {
  const _ChatHistorySliver({required super.delegate, required this.controller});

  final ChatScrollController controller;

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _RenderChatHistory(
        childManager: context as SliverMultiBoxAdaptorElement,
        controller: controller,
      );
}

class _RenderChatHistory extends RenderSliverList {
  _RenderChatHistory({required super.childManager, required this.controller});

  final ChatScrollController controller;

  double? distanceTo(RenderBox box, RenderBox child) {
    final offset = childScrollOffset(child);
    if (offset == null) return null;
    return offset +
        child.size.height -
        box.localToGlobal(Offset.zero, ancestor: child).dy;
  }

  @override
  void performLayout() {
    super.performLayout();
    final anchor = controller._anchor;
    if (anchor == null || geometry!.scrollOffsetCorrection != null) return;

    final child = _sliverChildOf(anchor.box);
    if (!anchor.box.attached || child.parent != this) {
      controller.releaseReadingPosition();
      return;
    }
    final distance = distanceTo(anchor.box, child);
    if (distance == null) return;
    final height = constraints.viewportMainAxisExtent;
    controller._anchor = (
      box: anchor.box,
      distance: distance,
      viewportHeight: height,
    );

    final correction = distance - anchor.distance;
    if (height != anchor.viewportHeight || correction.abs() < .01) return;

    // The viewport retries this layout before painting the corrected offset.
    final position = controller.position as _ChatScrollPosition;
    position.reserveSpaceFor(position.pixels + correction);
    geometry = SliverGeometry(scrollOffsetCorrection: correction);
  }
}

class _ChatScrollPosition extends ScrollPositionWithSingleContext {
  _ChatScrollPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
    required this.composerInset,
  });

  final double Function() composerInset;
  double? _previousComposerInset;
  double _reservedMin = 0;

  void reserveSpaceFor(double target) {
    _reservedMin = math.min(_reservedMin, target);
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final inset = composerInset();
    final insetChange = inset - (_previousComposerInset ?? inset);
    _previousComposerInset = inset;
    // In the reversed list, an equal offset change cancels the change in
    // bottom padding while reading older messages. At the latest end the
    // padding can grow so the last card always clears the composer.
    if (hasPixels && pixels > 0 && insetChange.abs() >= .01) {
      final updated = (pixels + insetChange).clamp(0.0, maxScrollExtent);
      if ((updated - pixels).abs() >= .01) {
        correctPixels(updated);
        return false;
      }
    }
    // At the latest end there is no offset to spend on a shrinking card.
    // Keep the corresponding space until scrolling or new content uses it.
    _reservedMin = math.max(_reservedMin, math.min(0, pixels));
    return super.applyContentDimensions(
      math.min(minScrollExtent, _reservedMin),
      maxScrollExtent,
    );
  }
}
