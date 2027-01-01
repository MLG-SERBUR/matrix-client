import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:eleflant/loopback_page.dart';

void main() {
  testWidgets('loopback page renders, slider disabled before start',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: LoopbackPage()));
    expect(find.text('Start loopback'), findsOneWidget);
    expect(find.textContaining('Remote track volume: 100%'), findsOneWidget);
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.onChanged, isNull);
    expect(slider.max, 2.0);
  });
}
