// Driving the transaction preparation screen from a test.
//
// The screen is a long lazy list, so a widget below the fold is not built or
// not hit-testable until it is scrolled to AND the frame after has been
// pumped: ensureVisible alone is not enough (the first version of these tests
// tapped at y=1216 on an 844-high phone and hit nothing).
import 'package:broka/features/safe_payment/counterparty_details.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A phone-sized view, so what is below the fold really is.
void usePhoneView(WidgetTester tester) {
  tester.view.physicalSize = const Size(390 * 3.0, 844 * 3.0);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
}

/// Lets a pushed route finish sliding in.
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Brings [f] on screen. The screen is a lazy list: a widget far below the
/// fold does not exist until it has been scrolled near, and ensureVisible
/// cannot find what is not built. So scroll the screen's own list until the
/// widget exists (up or down, from wherever it is now), then bring it fully in.
Future<void> reveal(WidgetTester tester, Finder f) async {
  if (f.evaluate().isEmpty) {
    final list = find.byType(Scrollable).first;
    await tester.drag(list, const Offset(0, 100000)); // back to the top, so a target above is found too
    await tester.pump();
    await tester.scrollUntilVisible(f, 300, scrollable: list);
  }
  await tester.ensureVisible(f);
  await tester.pump();
}

/// Scrolls [f] fully on screen, then taps it.
Future<void> tapVisible(WidgetTester tester, Finder f) async {
  await reveal(tester, f);
  await tester.tap(f);
  await tester.pump();
}

/// Types into a field that may be below the fold.
Future<void> typeInto(WidgetTester tester, Key key, String text) async {
  final f = find.byKey(key);
  await reveal(tester, f);
  await tester.enterText(f, text);
  await tester.pump();
}

/// Everything a person does on the preparation screen short of leaving it:
/// pick a side, fill in what they know, and press Review details.
Future<void> fillAndReview(
  WidgetTester tester, {
  TransactionRole? role = TransactionRole.buying,
  String name = '',
  String phone = '',
  String email = '',
}) async {
  if (role != null) await tapVisible(tester, find.byKey(Key('prep-role-${role.name}')));
  if (name.isNotEmpty) await typeInto(tester, const Key('prep-name'), name);
  if (phone.isNotEmpty) await typeInto(tester, const Key('prep-phone'), phone);
  if (email.isNotEmpty) await typeInto(tester, const Key('prep-email'), email);
  await tapVisible(tester, find.byKey(const Key('prep-review')));
}

/// [fillAndReview], then the one button that opens the provider.
Future<void> prepareAndContinue(
  WidgetTester tester, {
  TransactionRole? role = TransactionRole.buying,
  String name = '',
  String phone = '0712345678',
  String email = '',
}) async {
  await fillAndReview(tester, role: role, name: name, phone: phone, email: email);
  await tapVisible(tester, find.byKey(const Key('prep-continue')));
}

/// All the text currently built on screen, for "this never appears" checks.
String allText(WidgetTester tester) {
  final out = StringBuffer();
  for (final w in tester.widgetList<Text>(find.byType(Text))) {
    out.write('${w.data ?? w.textSpan?.toPlainText() ?? ''}\n');
  }
  for (final w in tester.widgetList<EditableText>(find.byType(EditableText))) {
    out.write('${w.controller.text}\n');
  }
  return out.toString();
}
