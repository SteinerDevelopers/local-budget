package dev.steiner.local_budget

import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import androidx.core.app.ActivityCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File

/**
 * Native half of the E6 §3 free→paid transfer channel
 * (`dev.steiner.local_budget/transfer`). One bridge compiled into both
 * flavors; each side simply calls its half (design e6-monetization §3):
 *
 *  - `stage` (free): Dart has already built the encrypted snapshot — the
 *    same envelope as a manual backup with the compiled-in transfer
 *    passphrase. Kotlin only spools it to `filesDir/transfer/staged.lzb`
 *    for the flavor-free app's `TransferProvider` to serve. It never
 *    *generates* anything: the provider must stay trivially correct, so
 *    backup-building stays in Dart where the tests live.
 *  - `pull` / `snapshotMeta` / `freeAvailable` (pro): read the free app's
 *    provider — a dangerous-permission ContentProvider, so Pro must
 *    hold the TRANSFER grant first (`requestPermission` below). The
 *    grant works across signers, which Play App Signing requires: Pro
 *    is Google-signed, free is self-signed, and a signature grant
 *    would never hold on Play-installed builds. The provider serves
 *    only encrypted backup bytes, so the wider grant exposes no
 *    plaintext.
 *  - `proInstalled` (free): the Get Pro page's honest "already have it?"
 *    note, via the manifest `<queries>` entry.
 *
 * Every failure collapses to `null`/`false`: the UI hides the row or shows
 * the one §6 snackbar, never a stack trace. And no code path here touches
 * the network (decision 8).
 */
class TransferBridge(private val activity: Activity) {

    /** One permission prompt at a time; its reply waits on the activity
     *  callback, mirroring MainActivity's SAF pending-reply pattern. */
    private var pendingPermissionResult: Result? = null

    private val context: Context get() = activity

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "freeAvailable" -> result.success(freeAvailable())
                    "requestPermission" -> requestPermission(result)
                    "proInstalled" -> result.success(proInstalled())
                    "stage" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        if (bytes == null) {
                            result.error("stage", "missing bytes", null)
                        } else {
                            stage(bytes)
                            result.success(null)
                        }
                    }
                    "pull" -> result.success(pull())
                    "snapshotMeta" -> result.success(snapshotMeta())
                    "localSnapshotMeta" -> result.success(localSnapshotMeta())
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                // One honest failure signal; the Dart side maps it to the
                // §6 copy ("Couldn't read from the free app…").
                result.error("transfer", e.message, null)
            }
        }
    }

    /** Does a Steiner Budget transfer provider resolve on this device? (Pro
     *  asks; resolution alone does not imply the grant — see
     *  requestPermission.) */
    @Suppress("DEPRECATION") // PackageManager is still the direct metadata probe
    private fun freeAvailable(): Boolean =
        context.packageManager.resolveContentProvider(AUTHORITY, 0) != null

    /** Pro side: hold the TRANSFER grant. Already granted → true at once;
     *  otherwise one system prompt, answered via onPermissionResult. */
    private fun requestPermission(result: Result) {
        if (activity.checkSelfPermission(PERMISSION) == PackageManager.PERMISSION_GRANTED) {
            result.success(true)
            return
        }
        if (pendingPermissionResult != null) {
            result.error("busy", "A transfer permission prompt is already open", null)
            return
        }
        pendingPermissionResult = result
        try {
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(PERMISSION),
                REQ_TRANSFER_PERMISSION,
            )
        } catch (e: Exception) {
            // Never leave a stale pending result behind: it would wedge
            // every later request behind "busy".
            pendingPermissionResult = null
            result.error("transfer", e.message, null)
        }
    }

    /** Activity teardown: a pending prompt's Result dies with the activity;
     *  resolve it as an error so the Dart side completes instead of hanging
     *  forever, then start clean. */
    fun clearPending() {
        pendingPermissionResult?.error(
            "cancelled",
            "Transfer permission request was cancelled by teardown",
            null,
        )
        pendingPermissionResult = null
    }

    /** MainActivity forwards its permission callback here. */
    fun onPermissionResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQ_TRANSFER_PERMISSION) return
        val reply = pendingPermissionResult ?: return
        pendingPermissionResult = null
        reply.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
    }

    private fun hasPermission(): Boolean =
        activity.checkSelfPermission(PERMISSION) == PackageManager.PERMISSION_GRANTED

    /** Free side only: is the paid listing installed next door? */
    private fun proInstalled(): Boolean = try {
        context.packageManager.getPackageInfo(PRO_PACKAGE, 0)
        true
    } catch (_: Exception) {
        false
    }

    /** Atomic publish: temp file + rename, so the provider never serves a
     *  half-written snapshot no matter when Pro taps "Transfer". */
    private fun stage(bytes: ByteArray) {
        val dir = File(context.filesDir, "transfer").apply { mkdirs() }
        val tmp = File(dir, "staged.tmp")
        tmp.writeBytes(bytes)
        val staged = File(dir, "staged.lzb")
        if (!tmp.renameTo(staged)) {
            // Rename across filesystems is the only failure worth handling.
            // Copy to a second temp first: writing straight over staged.lzb
            // would serve a half-written snapshot, breaking the atomic
            // publish this method promises.
            val fallback = File(dir, "staged.fallback.tmp")
            tmp.copyTo(fallback, overwrite = true)
            if (!fallback.renameTo(staged)) {
                // Never report success on a publish that did not happen:
                // Pro would read the stale snapshot while the UI said
                // "Copied". Fail loudly and clean the temps.
                fallback.delete()
                tmp.delete()
                throw IllegalStateException("transfer stage rename failed")
            }
            tmp.delete()
        }
    }

    /** Pro side: spool the provider's stream into cacheDir and hand Dart
     *  the path; Dart reads it once and deletes it (see transfer.dart).
     *  Without the grant the provider refuses — same null answer. */
    private fun pull(): String? {
        if (!hasPermission()) return null
        val uri = Uri.parse("content://$AUTHORITY/snapshot")
        return try {
            context.contentResolver.openInputStream(uri)?.use { input ->
                val spool = File(context.cacheDir, "transfer-spool.lzb")
                spool.outputStream().use { output -> input.copyTo(output) }
                spool.absolutePath
            }
        } catch (_: Exception) {
            null // no provider, nothing staged, or refused — same answer
        }
    }

    /** Free side: (size, mtime) of its own staged file, read locally.
     *  The provider path is grant-gated and the free app does not hold
     *  its own dangerous permission, so restaging must not go through
     *  snapshotMeta() or it would always stop at the null gate. */
    private fun localSnapshotMeta(): Map<String, Long>? {
        val staged = File(File(context.filesDir, "transfer"), "staged.lzb")
        if (!staged.exists()) return null
        return mapOf("size" to staged.length(), "mtimeMs" to staged.lastModified())
    }

    /** Pro side: (size, mtime) for the freshness line in Manage. */
    private fun snapshotMeta(): Map<String, Long>? {
        if (!hasPermission()) return null
        val uri = Uri.parse("content://$AUTHORITY/snapshot")
        return try {
            context.contentResolver
                .query(uri, arrayOf("size", "mtime"), null, null, null)
                ?.use { cursor ->
                    if (!cursor.moveToFirst()) return null
                    mapOf(
                        "size" to cursor.getLong(0),
                        "mtimeMs" to cursor.getLong(1),
                    )
                }
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        const val CHANNEL = "dev.steiner.local_budget/transfer"

        /** Mirrors the authority in src/free/AndroidManifest.xml and
         *  TransferProvider; three known places, one string, grep for it. */
        const val AUTHORITY = "dev.steiner.local_budget.transfer"

        /** The paid listing's applicationId (build.gradle.kts suffix). */
        const val PRO_PACKAGE = "dev.steiner.local_budget.pro"

        /** Mirrors the <permission> in src/free/AndroidManifest.xml. */
        const val PERMISSION = "dev.steiner.local_budget.permission.TRANSFER"

        private const val REQ_TRANSFER_PERMISSION = 0x4306
    }
}
