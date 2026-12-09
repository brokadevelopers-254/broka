// Choosing the other person from the phone's own contacts, without BROKA ever
// reading the address book.
//
// WHY THIS IS NOT A CONTACTS PLUGIN OR A PERMISSION. The system's contact
// picker runs in the system's own process: the person browses their contacts
// there, taps ONE phone number (or one email address), and the app is handed
// that one value and a name - not a list, and not access to the rest.
//
//   Android  ACTION_PICK on the Phone (or Email) data table. The picker grants
//            this app read access to the single row that was tapped, so
//            READ_CONTACTS is neither declared nor asked for
//            (android .../ContactPicker.kt).
//   iOS      CNContactPickerViewController with the one property shown
//            (ios/Runner/ContactPicker.swift). It needs no authorisation, so
//            the Podfile keeps PERMISSION_CONTACTS=0 and permission_handler is
//            not involved.
//
// Not a Flutter plugin, for the reason the document and share channels are
// not: CI builds with a pinned Flutter and Android Gradle Plugin, and this is
// the whole of what is needed.
//
// IT IS ALWAYS OPTIONAL. Typing the details, and asking for them through the
// share sheet, work without any of this: a phone with no contacts app, a
// picker that fails, or a platform that has none (the web, a test) leaves the
// rest of the screen exactly as it was.
import 'package:flutter/services.dart';

/// What the person can pick from their contacts.
enum ContactField { phone, email }

/// The one thing the person tapped, and the name it belongs to.
class PickedContact {
  const PickedContact({required this.value, this.name});

  /// The phone number or email address, as the contacts app has it.
  final String value;
  final String? name;
}

/// Why nothing was picked, when it was not the person's choice.
enum ContactPickerProblem {
  /// This phone has no contact picker (or this platform has none).
  unavailable,

  /// The system refused: the person declined, or a policy blocks it.
  denied,

  /// It failed in some other way.
  failed,
}

class ContactPickerException implements Exception {
  const ContactPickerException(this.problem);
  final ContactPickerProblem problem;

  @override
  String toString() => 'ContactPickerException(${problem.name})';
}

abstract class ContactPicker {
  /// The contact the person chose, or null if they closed the picker without
  /// choosing - which is not an error. Throws [ContactPickerException] when
  /// the picker could not be used.
  Future<PickedContact?> pick(ContactField field);
}

/// The system pickers, over a method channel.
class PlatformContactPicker implements ContactPicker {
  const PlatformContactPicker([this._channel = const MethodChannel(channelName)]);

  static const channelName = 'com.broka.app/contact_picker';

  final MethodChannel _channel;

  @override
  Future<PickedContact?> pick(ContactField field) async {
    final Object? answer;
    try {
      answer = await _channel.invokeMethod<Object?>('pick', {'field': field.name});
    } on MissingPluginException {
      throw const ContactPickerException(ContactPickerProblem.unavailable);
    } on PlatformException catch (e) {
      throw ContactPickerException(switch (e.code) {
        'unavailable' => ContactPickerProblem.unavailable,
        'permission_denied' || 'denied' => ContactPickerProblem.denied,
        _ => ContactPickerProblem.failed,
      });
    }
    if (answer is! Map) return null; // closed without choosing
    final value = answer['value'];
    if (value is! String || value.trim().isEmpty) return null;
    final name = answer['name'];
    return PickedContact(
      value: value.trim(),
      name: name is String && name.trim().isNotEmpty ? name.trim() : null,
    );
  }
}
