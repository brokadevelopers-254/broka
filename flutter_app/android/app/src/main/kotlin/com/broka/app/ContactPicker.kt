package com.broka.app

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.ContactsContract
import android.util.Log
import io.flutter.plugin.common.MethodChannel

/**
 * Choosing the other person from the phone's contacts, for the escrow
 * preparation step (lib/features/safe_payment/contact_picker.dart).
 *
 * NO PERMISSION, ON PURPOSE. The system's contact picker runs in the contacts
 * app: the person browses there and taps ONE phone number or ONE email
 * address, and Android grants this app temporary read access to that single
 * row. So READ_CONTACTS is not declared in the manifest and is not requested;
 * the address book is never read, only the row that was tapped. Nothing is
 * kept: the name and the value go back to Dart once.
 *
 * The pick is on the Phone or the Email table, not on Contacts: a Contacts
 * pick returns a contact, whose numbers and addresses live in the Data table
 * and need READ_CONTACTS to read. Picking a Phone row returns the very row we
 * may read - one number, with the name beside it.
 *
 * Not a Flutter plugin, for the reason ChatDocuments is not (CI builds with a
 * pinned Flutter and Android Gradle Plugin).
 */
object ContactPicker {
    private const val TAG = "ContactPicker"

    /** The intent that opens the picker for [field] ("phone" or "email"), or null for any other. */
    fun intentFor(field: String?): Intent? {
        val table = when (field) {
            "phone" -> ContactsContract.CommonDataKinds.Phone.CONTENT_URI
            "email" -> ContactsContract.CommonDataKinds.Email.CONTENT_URI
            else -> return null
        }
        return Intent(Intent.ACTION_PICK, table)
    }

    /**
     * Reads the row the person picked and answers Dart with {name, value}, or
     * null when they closed the picker without choosing. Reads only [uri], the
     * row Android granted, and never the table around it.
     */
    fun answer(resolver: ContentResolver, field: String?, uri: Uri?, result: MethodChannel.Result) {
        if (uri == null) {
            result.success(null)
            return
        }
        val (valueColumn, nameColumn) = when (field) {
            "phone" -> ContactsContract.CommonDataKinds.Phone.NUMBER to
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME
            "email" -> ContactsContract.CommonDataKinds.Email.ADDRESS to
                ContactsContract.CommonDataKinds.Email.DISPLAY_NAME
            else -> {
                result.success(null)
                return
            }
        }
        try {
            resolver.query(uri, arrayOf(valueColumn, nameColumn), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val value = cursor.getString(cursor.getColumnIndexOrThrow(valueColumn))
                    val name = cursor.getString(cursor.getColumnIndexOrThrow(nameColumn))
                    if (!value.isNullOrBlank()) {
                        result.success(mapOf("value" to value, "name" to name))
                        return
                    }
                }
            }
            result.success(null)
        } catch (e: SecurityException) {
            // The system did not grant the row (a picker that does not honour
            // the grant). Say so; Dart keeps manual entry and the share sheet.
            Log.w(TAG, "the picked contact could not be read: no grant")
            result.error("permission_denied", "The contact could not be read", null)
        } catch (e: Exception) {
            Log.w(TAG, "could not read the picked contact: ${e.javaClass.simpleName}")
            result.error("failed", "The contact could not be read", null)
        }
    }
}
