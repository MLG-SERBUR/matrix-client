import 'package:eleflant/smooth_scroll.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('target accumulates notches and clamps', () {
    expect(smoothTarget(0, null, 100, 0, 1000), 100);
    expect(smoothTarget(30, 100, 100, 0, 1000), 200);
    expect(smoothTarget(950, null, 100, 0, 1000), 1000);
    expect(smoothTarget(50, null, -100, 0, 1000), 0);
    expect(isMouseWheelDelta(100), isTrue);
    expect(isMouseWheelDelta(12), isFalse);
  });

  Future<SmoothScrollController> pumpList(WidgetTester tester) async {
    final c = SmoothScrollController();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SmoothTimeline(
          controller: c,
          child: ListView.builder(
            controller: c,
            itemCount: 200,
            itemBuilder: (_, i) => SizedBox(height: 50, child: Text('$i')),
          ),
        ),
      ),
    ));
    return c;
  }

  testWidgets('mouse wheel animates instead of jumping', (tester) async {
    final c = await pumpList(tester);
    await tester.sendEventToBinding(const PointerScrollEvent(
        position: Offset(200, 200),
        scrollDelta: Offset(0, 100),
        kind: PointerDeviceKind.mouse));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.offset, greaterThan(0));
    expect(c.offset, lessThan(100));
    await tester.pumpAndSettle();
    expect(c.offset, 100);
  });

  testWidgets('trackpad small delta is immediate', (tester) async {
    final c = await pumpList(tester);
    await tester.sendEventToBinding(const PointerScrollEvent(
        position: Offset(200, 200),
        scrollDelta: Offset(0, 12),
        kind: PointerDeviceKind.trackpad));
    await tester.pump();
    expect(c.offset, 12);
  });

  testWidgets('PageDown and End keys scroll timeline', (tester) async {
    final c = await pumpList(tester);
    await tester.tapAt(const Offset(200, 200));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expect(c.offset, greaterThan(400));
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(c.offset, c.position.maxScrollExtent);
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.pumpAndSettle();
    expect(c.offset, 0);
  });
}
