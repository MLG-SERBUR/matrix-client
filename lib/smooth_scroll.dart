import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Mouse wheels report large discrete deltas; trackpads report many small
/// ones and already scroll naturally, so only large deltas get animated.
bool isMouseWheelDelta(double delta) => delta.abs() >= 40;

/// Accumulate wheel notches onto the in-flight target so fast scrolling
/// stays snappy instead of restarting from the current pixel offset.
double smoothTarget(
        double pixels, double? target, double delta, double min, double max) =>
    math.min(math.max((target ?? pixels) + delta, min), max);

class SmoothScrollController extends ScrollController {
  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics,
          ScrollContext context, ScrollPosition? oldPosition) =>
      SmoothScrollPosition(
          physics: physics, context: context, oldPosition: oldPosition);
}

class SmoothScrollPosition extends ScrollPositionWithSingleContext {
  SmoothScrollPosition(
      {required super.physics, required super.context, super.oldPosition});

  double? _target;

  @override
  void pointerScroll(double delta) {
    if (!isMouseWheelDelta(delta)) {
      _target = null;
      super.pointerScroll(delta); // trackpad: natural, immediate
      return;
    }
    _target =
        smoothTarget(pixels, _target, delta, minScrollExtent, maxScrollExtent);
    animateTo(_target!,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic);
  }

  @override
  void jumpTo(double value) {
    _target = null;
    super.jumpTo(value);
  }

  @override
  Drag drag(DragStartDetails details, VoidCallback dragCancelCallback) {
    _target = null;
    return super.drag(details, dragCancelCallback);
  }
}

/// Timeline wrapper: smooth wheel, visible interactive scrollbar,
/// PageUp/PageDown/Home/End when the timeline has focus (click it).
class SmoothTimeline extends StatefulWidget {
  const SmoothTimeline(
      {super.key, required this.controller, required this.child});
  final SmoothScrollController controller;
  final Widget child;

  @override
  State<SmoothTimeline> createState() => _SmoothTimelineState();
}

class _SmoothTimelineState extends State<SmoothTimeline> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _animate(double target) {
    final pos = widget.controller.position;
    widget.controller.animateTo(
        target.clamp(pos.minScrollExtent, pos.maxScrollExtent),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic);
  }

  KeyEventResult _keys(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (!widget.controller.hasClients) return KeyEventResult.ignored;
    final pos = widget.controller.position;
    final page = pos.viewportDimension * 0.9;
    final target = switch (event.logicalKey) {
      LogicalKeyboardKey.pageDown => pos.pixels + page,
      LogicalKeyboardKey.pageUp => pos.pixels - page,
      LogicalKeyboardKey.home => pos.minScrollExtent,
      LogicalKeyboardKey.end => pos.maxScrollExtent,
      _ => null,
    };
    if (target == null) return KeyEventResult.ignored;
    _animate(target);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
        focusNode: _focus,
        onKeyEvent: _keys,
        child: Listener(
          onPointerDown: (_) => _focus.requestFocus(),
          child: Scrollbar(
            controller: widget.controller,
            thumbVisibility: true,
            interactive: true,
            child: widget.child,
          ),
        ),
      );
}
