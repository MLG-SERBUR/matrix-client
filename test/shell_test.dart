import 'package:eleflant/shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shell shows spaces rooms timeline composer', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: ShellPage()));
    expect(find.text('General'), findsWidgets);
    expect(find.textContaining('Caption travels'), findsOneWidget);
    expect(find.byType(TextField), findsWidgets);
  });
  testWidgets('call panel volume sliders', (t) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: ShellPage()));
    await t.tap(find.byTooltip('Call'));
    await t.pumpAndSettle();
    expect(find.byType(Slider), findsNWidgets(4));
    expect(find.textContaining('Jon (screen)'), findsOneWidget);
  });
}
