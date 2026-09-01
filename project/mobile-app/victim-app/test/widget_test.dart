import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:victim_app/screens/zone_picker_screen.dart';

void main() {
  testWidgets('Zone picker renders all three seeded wards and reports the tapped one', (tester) async {
    String? chosen;
    await tester.pumpWidget(MaterialApp(
      home: ZonePickerScreen(onChosen: (z) => chosen = z),
    ));

    expect(find.text('Zone A — Riverside Ward'), findsOneWidget);
    expect(find.text('Zone B — Low-Lying Ward'), findsOneWidget);
    expect(find.text('Zone C — Relief Route Ward'), findsOneWidget);

    await tester.tap(find.text('Zone B — Low-Lying Ward'));
    await tester.pump();

    expect(chosen, 'Zone B — Low-Lying Ward');
  });
}
