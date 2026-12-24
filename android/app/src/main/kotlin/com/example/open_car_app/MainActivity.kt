package com.example.open_car_app

import android.app.Activity
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    /** The Dart call waiting for the system file picker, if one is open. */
    private var pendingPick: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Lets the app read a small text file the user picks (a certificate or
        // key in PEM), without a plugin or any storage permission: the system
        // picker grants access to that one file only.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FILES_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickTextFile" -> pickTextFile(result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STATE_CHECK_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "schedule" -> {
                        StateCheckWorker.schedule(
                            applicationContext,
                            call.argument<Boolean>("enabled") == true,
                        )
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BLUETOOTH_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "forgetDevice" ->
                        result.success(forgetDevice(call.argument<String>("address")))
                    "bondedDevices" -> result.success(bondedDevices())
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Removes this phone's bond with a device, like Forget in the Bluetooth
     * settings. [BluetoothDevice] has no public method for it, so this returns
     * false where Android refuses, and the app tells the user to do it.
     */
    private fun forgetDevice(address: String?): Boolean =
        try {
            val device =
                getSystemService(BluetoothManager::class.java).adapter.getRemoteDevice(address)
            device.bondState == BluetoothDevice.BOND_NONE ||
                BluetoothDevice::class.java.getMethod("removeBond").invoke(device) == true
        } catch (e: Exception) {
            Log.w("MainActivity", "Can't forget the Bluetooth device", e)
            false
        }

    /**
     * The Bluetooth LE devices this phone is bonded with. The services are
     * those Android remembers, if any. Empty without the permission or with
     * Bluetooth off.
     */
    private fun bondedDevices(): List<Map<String, Any?>> =
        try {
            getSystemService(BluetoothManager::class.java).adapter.bondedDevices
                .filter { it.type != BluetoothDevice.DEVICE_TYPE_CLASSIC }
                .map { device ->
                    mapOf(
                        "address" to device.address,
                        "name" to device.name,
                        "uuids" to device.uuids.orEmpty().map { it.toString() },
                    )
                }
        } catch (e: Exception) {
            Log.w("MainActivity", "Can't list the bonded Bluetooth devices", e)
            emptyList()
        }

    private fun pickTextFile(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "A file is already being picked", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            // PEM files come with many types (or none), so any file is offered
            // and the app checks what it reads.
            type = "*/*"
        }
        try {
            pendingPick = result
            startActivityForResult(intent, PICK_TEXT_FILE)
        } catch (e: Exception) {
            pendingPick = null
            result.error("unavailable", e.message, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != PICK_TEXT_FILE) return
        val result = pendingPick ?: return
        pendingPick = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        // Off the main thread: the file may come from a slow provider.
        val main = Handler(Looper.getMainLooper())
        Thread {
            try {
                val picked = readTextFile(uri)
                main.post { result.success(picked) }
            } catch (e: FileTooLargeException) {
                main.post { result.error("too_large", e.message, null) }
            } catch (e: Exception) {
                main.post { result.error("unreadable", e.message, null) }
            }
        }.start()
    }

    private fun readTextFile(uri: Uri): Map<String, String> {
        val bytes = contentResolver.openInputStream(uri)?.use { input ->
            val buffer = input.readNBytesCompat(MAX_TEXT_FILE_BYTES + 1)
            if (buffer.size > MAX_TEXT_FILE_BYTES) {
                throw FileTooLargeException("Larger than $MAX_TEXT_FILE_BYTES bytes")
            }
            buffer
        } ?: throw IllegalStateException("The file can't be opened")
        return mapOf("name" to displayName(uri), "text" to String(bytes, Charsets.UTF_8))
    }

    private fun displayName(uri: Uri): String {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val name = cursor.getString(0)
                    if (!name.isNullOrEmpty()) return name
                }
            }
        return uri.lastPathSegment ?: ""
    }

    private class FileTooLargeException(message: String) : Exception(message)

    companion object {
        private const val BLUETOOTH_CHANNEL = "opencar/bluetooth"
        private const val FILES_CHANNEL = "opencar/files"
        private const val STATE_CHECK_CHANNEL = "opencar/state_check"
        private const val PICK_TEXT_FILE = 0x0CA7

        // Far more than a certificate chain or key; anything bigger is the
        // wrong file.
        private const val MAX_TEXT_FILE_BYTES = 64 * 1024

        /** Reads at most [limit] bytes (InputStream.readNBytes needs API 33). */
        private fun java.io.InputStream.readNBytesCompat(limit: Int): ByteArray {
            val out = java.io.ByteArrayOutputStream()
            val chunk = ByteArray(8 * 1024)
            while (out.size() < limit) {
                val read = read(chunk, 0, minOf(chunk.size, limit - out.size()))
                if (read < 0) break
                out.write(chunk, 0, read)
            }
            return out.toByteArray()
        }
    }
}
