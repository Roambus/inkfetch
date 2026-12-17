package app.inkfetch.downloader

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import android.provider.DocumentsContract
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "app.inkfetch/native"
        private const val EVENT_CHANNEL = "app.inkfetch/native_events"
        private const val REQUEST_TREE = 4201
        private const val REQUEST_VPN = 4202
        private const val REQUEST_INSTALL_UNKNOWN_SOURCES = 4203
        private const val REQUEST_NOTIFICATIONS = 4204
        private const val COPY_EVENT_INTERVAL_MS = 150L
        private const val MIME_APK = "application/vnd.android.package-archive"
        private const val MIME_DIRECTORY = DocumentsContract.Document.MIME_TYPE_DIR
    }

    private var pendingResult: MethodChannel.Result? = null
    private var eventSink: EventChannel.EventSink? = null
    private val ioExecutor = Executors.newSingleThreadExecutor()

    /** 等待 VPN 授权期间暂存的启动参数。 */
    private var pendingVpnRequest: Map<String, String>? = null
    private var pendingVpnResult: MethodChannel.Result? = null

    /** 等待“允许安装未知应用”设置返回期间暂存的 APK Intent。 */
    private var pendingInstallResult: MethodChannel.Result? = null
    private var pendingInstallIntent: Intent? = null
    private var pendingInstallUri: Uri? = null
    private var notificationPermissionResult: MethodChannel.Result? = null
    private val pendingNotificationActions = ArrayDeque<String>()

    @Volatile
    private var cancelCopy = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "app.inkfetch/secure"
        ).setMethodCallHandler { call, result ->
            try {
                val value = call.argument<String>("value") ?: ""
                when (call.method) {
                    "protect" -> result.success(protectSecret(value))
                    "unprotect" -> result.success(unprotectSecret(value))
                    else -> result.notImplemented()
                }
            } catch (error: Throwable) {
                result.error("secure_error", error.message ?: "安全存储失败", null)
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "defaultDownloadDir" -> {
                        val dir = getExternalFilesDir(null) ?: filesDir
                        result.success(dir.absolutePath)
                    }
                    "getAbi" -> {
                        result.success(Build.SUPPORTED_ABIS.firstOrNull() ?: "")
                    }
                    "isMetered" -> {
                        try {
                            val manager = getSystemService(ConnectivityManager::class.java)
                            result.success(manager?.isActiveNetworkMetered ?: true)
                        } catch (_: Throwable) {
                            // 无法核实时按计费处理，避免在不知情时消耗移动流量。
                            result.success(true)
                        }
                    }
                    "hasDirectoryAccess" -> {
                        val tree = call.argument<String>("treeUri")
                        if (tree.isNullOrBlank()) {
                            result.success(false)
                        } else {
                            try {
                                val uri = Uri.parse(tree)
                                val flags = persistedTreeFlags(uri)
                                val required = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                                result.success(flags and required == required)
                            } catch (_: Throwable) {
                                result.success(false)
                            }
                        }
                    }
                    "pickDirectory" -> launchDirectoryPicker(result)
                    "availableTreeSpace" -> {
                        val tree = call.argument<String>("treeUri")
                        result.success(if (tree == null) null else treeAvailableBytes(tree))
                    }
                    "saveToDirectory" -> {
                        val src = call.argument<String>("srcPath")
                        val tree = call.argument<String>("treeUri")
                        val name = call.argument<String>("fileName") ?: "download.bin"
                        if (src == null || tree == null) {
                            result.error("bad_args", "缺少保存参数", null)
                        } else {
                            cancelCopy = false
                            ioExecutor.execute {
                                try {
                                    val saved = saveToTree(src, tree, name)
                                    runOnUiThread { result.success(saved) }
                                } catch (cancelled: CopyCancelledException) {
                                    runOnUiThread { result.success(null) }
                                } catch (error: Throwable) {
                                    runOnUiThread {
                                        result.error(
                                            "save_failed",
                                            error.message ?: "保存到文件夹失败",
                                            null
                                        )
                                    }
                                }
                            }
                        }
                    }
                    "cancelCopyToDirectory" -> {
                        cancelCopy = true
                        result.success(true)
                    }
                    "deleteSavedDocument" -> {
                        val rawUri = call.argument<String>("uri")
                        if (rawUri == null) {
                            result.error("bad_args", "缺少文件 URI", null)
                        } else {
                            ioExecutor.execute {
                                try {
                                    val uri = Uri.parse(rawUri)
                                    if (uri.scheme != "content") {
                                        throw SecurityException("只允许删除本应用保存的文档")
                                    }
                                    val deleted = DocumentsContract.deleteDocument(
                                        contentResolver,
                                        uri
                                    )
                                    runOnUiThread { result.success(deleted) }
                                } catch (error: Throwable) {
                                    runOnUiThread {
                                        result.error(
                                            "delete_failed",
                                            error.message ?: "无法删除已保存文件",
                                            null
                                        )
                                    }
                                }
                            }
                        }
                    }
                    "getAvailableSpace" -> {
                        val path = call.argument<String>("path")
                        if (path == null) {
                            result.success(null)
                        } else {
                            ioExecutor.execute {
                                val available = try {
                                    val canonical = java.io.File(path).canonicalFile
                                    val roots = listOfNotNull(
                                        filesDir,
                                        cacheDir,
                                        getExternalFilesDir(null)
                                    )
                                    val allowed = roots.any { root ->
                                        val rootPath = root.canonicalFile.toPath()
                                        canonical.toPath().startsWith(rootPath)
                                    }
                                    if (allowed) {
                                        val stat = android.os.StatFs(canonical.path)
                                        stat.availableBytes
                                    } else {
                                        null
                                    }
                                } catch (_: Throwable) {
                                    null
                                }
                                runOnUiThread { result.success(available) }
                            }
                        }
                    }
                    "requestNotificationPermission" -> {
                        requestNotificationPermission(result)
                    }
                    "startDownloadService" -> {
                        DownloadForegroundService.start(this, call.arguments as? Map<*, *> ?: emptyMap<String, Any>())
                        result.success(true)
                    }
                    "updateDownloadNotification" -> {
                        DownloadForegroundService.update(this, call.arguments as? Map<*, *> ?: emptyMap<String, Any>())
                        result.success(true)
                    }
                    "stopDownloadService" -> {
                        DownloadForegroundService.stop(this)
                        result.success(true)
                    }
                    "installApk", "installApkDetailed" -> {
                        val uri = call.argument<String>("uri")
                            ?: call.argument<String>("contentUri")
                        val path = call.argument<String>("path")
                        val structured = call.method == "installApkDetailed" ||
                            call.argument<Boolean>("structured") == true
                        installApk(
                            uri,
                            path,
                            installResultAdapter(result, structured)
                        )
                    }
                    "openFile" -> {
                        val uri = call.argument<String>("uri")
                        val path = call.argument<String>("path")
                        result.success(openFile(uri, path))
                    }
                    "openFolder" -> {
                        val tree = call.argument<String>("treeUri")
                        val path = call.argument<String>("path")
                        result.success(openFolder(tree, path))
                    }
                    "openUrl" -> {
                        val url = call.argument<String>("url")
                        result.success(openUrl(url))
                    }
                    "accelStart" -> startAccel(call, result)
                    "accelStop" -> {
                        val intent = Intent(this, GithubAccelVpnService::class.java)
                        intent.action = GithubAccelVpnService.ACTION_STOP
                        startService(intent)
                        result.success(true)
                    }
                    "accelStatus" -> {
                        result.success(GithubAccelVpnService.isActive)
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    offerNotificationAction(intent)
                    flushNotificationActions()
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                }
            })
    }

    private fun emitProgress(done: Long, total: Long) {
        val sink = eventSink ?: return
        runOnUiThread {
            sink.success(
                mapOf(
                    "type" to "copyProgress",
                    "done" to done,
                    "total" to total
                )
            )
        }
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33) {
            result.success(true)
            return
        }
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        if (notificationPermissionResult != null) {
            result.success(false)
            return
        }
        notificationPermissionResult = result
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_NOTIFICATIONS) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        notificationPermissionResult?.success(granted)
        notificationPermissionResult = null
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        offerNotificationAction(intent)
    }

    private fun offerNotificationAction(intent: Intent?) {
        val action = intent?.getStringExtra(DownloadForegroundService.EXTRA_NOTIFICATION_ACTION)
            ?: intent?.action
                ?.takeIf { it.startsWith("${DownloadForegroundService.NOTIFICATION_ACTION}.") }
                ?.removePrefix("${DownloadForegroundService.NOTIFICATION_ACTION}.")
        if (action == null) return
        intent?.removeExtra(DownloadForegroundService.EXTRA_NOTIFICATION_ACTION)
        intent?.action = Intent.ACTION_MAIN
        pendingNotificationActions.addLast(action)
        flushNotificationActions()
    }

    private fun flushNotificationActions() {
        val sink = eventSink ?: return
        while (pendingNotificationActions.isNotEmpty()) {
            val action = pendingNotificationActions.removeFirst()
            runOnUiThread {
                sink.success(mapOf("type" to "notificationAction", "action" to action))
            }
        }
    }

    /**
     * 启动 GitHub 加速 VPN。
     *
     * Android 要求使用 VpnService 必须先经用户同意（会弹系统授权框），
     * 所以这里分两步：没授权时先 prepare 拉起授权界面，授权后回到
     * onActivityResult 再真正启动。已经授权过就直接启动。
     */
    private fun startAccel(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        val domainIps = HashMap<String, String>()
        @Suppress("UNCHECKED_CAST")
        val raw = call.argument<Map<String, String>>("domainIps")
        raw?.forEach { (k, v) -> domainIps[k] = v }
        if (domainIps.isEmpty()) {
            result.error("no_ips", "没有可用的 IP 列表", null)
            return
        }
        val upstream = call.argument<String>("upstream") ?: "223.5.5.5"

        val intent = android.net.VpnService.prepare(this)
        if (intent != null) {
            // 需要用户先授权；把参数存起来，等 onActivityResult 再启动。
            pendingVpnRequest = domainIps + mapOf(
                GithubAccelVpnService.EXTRA_UPSTREAM to upstream
            )
            pendingVpnResult = result
            try {
                startActivityForResult(intent, REQUEST_VPN)
            } catch (e: Exception) {
                pendingVpnRequest = null
                pendingVpnResult = null
                result.error("vpn_prepare_failed", e.message ?: "无法请求 VPN 权限", null)
            }
            return
        }
        launchVpnService(domainIps, upstream)
        result.success(true)
    }

    private fun launchVpnService(domainIps: HashMap<String, String>, upstream: String) {
        val intent = Intent(this, GithubAccelVpnService::class.java).apply {
            action = GithubAccelVpnService.ACTION_START
            putExtra(GithubAccelVpnService.EXTRA_UPSTREAM, upstream)
            putExtra(GithubAccelVpnService.EXTRA_DOMAIN_IPS, domainIps)
        }
        // 用 startService：本服务不以前台服务方式运行（VPN 的常驻通知
        // 由系统负责），用 startForegroundService 会在 5 秒内因为
        // 没调用 startForeground 而被系统判为 ANR。
        startService(intent)
    }

    private fun launchDirectoryPicker(result: MethodChannel.Result) {
        if (pendingResult != null) {
            result.error("busy", "选择器已打开", null)
            return
        }
        pendingResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
            )
        }
        try {
            startActivityForResult(intent, REQUEST_TREE)
        } catch (error: Throwable) {
            pendingResult = null
            result.error("picker_failed", error.message ?: "无法打开文件夹选择器", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_INSTALL_UNKNOWN_SOURCES) {
            handleUnknownSourcesResult()
            return
        }
        if (requestCode == REQUEST_VPN) {
            val request = pendingVpnRequest
            val vpnResult = pendingVpnResult
            pendingVpnRequest = null
            pendingVpnResult = null
            if (resultCode != Activity.RESULT_OK || request == null) {
                vpnResult?.error("vpn_denied", "用户拒绝了 VPN 授权", null)
                return
            }
            val upstream = request[GithubAccelVpnService.EXTRA_UPSTREAM] ?: "223.5.5.5"
            val domainIps = HashMap<String, String>()
            request.forEach { (k, v) ->
                if (k != GithubAccelVpnService.EXTRA_UPSTREAM) domainIps[k] = v
            }
            try {
                launchVpnService(domainIps, upstream)
                vpnResult?.success(true)
            } catch (e: Exception) {
                vpnResult?.error("vpn_start_failed", e.message ?: "无法启动加速", null)
            }
            return
        }
        if (requestCode != REQUEST_TREE) return
        val result = pendingResult
        pendingResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result?.success(null)
            return
        }
        val persistedFlags = try {
            persistTreePermission(uri, data.flags)
        } catch (error: Throwable) {
            result?.error(
                "persist_permission_failed",
                error.message ?: "无法持久化所选文件夹的读写授权",
                null
            )
            return
        }
        result?.success(
            mapOf(
                // 保留原有 uri/name 字段；treeUri/persisted 是附加信息。
                "uri" to uri.toString(),
                "treeUri" to uri.toString(),
                "name" to treeDisplayName(uri),
                "persisted" to true,
                "flags" to persistedFlags
            )
        )
    }

    /**
     * SAF 首次授权必须真正落到 persistable permission，不能忽略异常后
     * 仍然把 tree URI 当成有效保存位置返回。优先使用系统在结果中授予的
     * flags，再尝试完整读写；最后通过 persistedUriPermissions 核实。
     */
    private fun persistTreePermission(tree: Uri, resultFlags: Int): Int {
        val read = Intent.FLAG_GRANT_READ_URI_PERMISSION
        val write = Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        val grantedInResult = resultFlags and (read or write)
        val attempts = linkedSetOf<Int>()
        if (grantedInResult != 0) attempts.add(grantedInResult)
        attempts.add(read or write)
        attempts.add(read)

        var lastError: Throwable? = null
        for (flags in attempts) {
            try {
                contentResolver.takePersistableUriPermission(tree, flags)
            } catch (error: Throwable) {
                lastError = error
            }
        }

        val persisted = contentResolver.persistedUriPermissions
            .filter { it.uri == tree }
            .fold(0) { flags, permission ->
                flags or
                    (if (permission.isReadPermission) read else 0) or
                    (if (permission.isWritePermission) write else 0)
            }
        if (persisted and (read or write) != (read or write)) {
            if (persisted != 0) {
                try {
                    contentResolver.releasePersistableUriPermission(tree, persisted)
                } catch (_: Throwable) {
                }
            }
            val reason = lastError?.message?.let { "：$it" } ?: ""
            throw SecurityException("所选文件夹未获得持久化读写授权$reason")
        }
        return persisted
    }

    private fun treeDisplayName(tree: Uri): String {
        return try {
            val docId = DocumentsContract.getTreeDocumentId(tree)
            val docUri = DocumentsContract.buildDocumentUriUsingTree(tree, docId)
            contentResolver.query(
                docUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            } ?: tree.lastPathSegment ?: "已选文件夹"
        } catch (_: Throwable) {
            tree.lastPathSegment ?: "已选文件夹"
        }
    }

    private fun saveToTree(
        srcPath: String,
        treeUriString: String,
        fileName: String
    ): Map<String, String> {
        val tree = Uri.parse(treeUriString)
        val write = Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        if (ensureTreePermission(tree, requireWrite = true) and write != write) {
            throw SecurityException("所选文件夹的读写授权已失效，请重新选择保存文件夹")
        }
        val rootId = DocumentsContract.getTreeDocumentId(tree)
        val directoryUri = DocumentsContract.buildDocumentUriUsingTree(tree, rootId)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, rootId)

        val existing = HashSet<String>()
        contentResolver.query(
            childrenUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null,
            null,
            null
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                cursor.getString(0)?.let { existing.add(it) }
            }
        }

        val extension = fileName.substringAfterLast('.', "")
        val baseName = if (extension.isEmpty()) {
            fileName
        } else {
            fileName.substring(0, fileName.length - extension.length - 1)
        }
        var name = fileName
        var counter = 1
        while (existing.contains(name)) {
            name = if (extension.isEmpty()) {
                "$baseName ($counter)"
            } else {
                "$baseName ($counter).$extension"
            }
            counter++
        }

        val mime = if (extension.isEmpty()) {
            "application/octet-stream"
        } else {
            MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(extension.lowercase())
                ?: "application/octet-stream"
        }

        val source = File(srcPath)
        if (!source.isFile) {
            throw IllegalStateException("已下载的临时文件不存在，请重新下载")
        }
        // 复制前做空间预检：避免复制到一半写满存储，留下半成品且临时文件
        // 占着双份空间。只对本地主存储的 SAF tree 能可靠查询，其余返回 null。
        val available = treeAvailableBytes(treeUriString)
        if (available != null && source.length() > 0 && available < source.length()) {
            throw IllegalStateException(
                "所选文件夹所在存储空间不足：需要 ${formatBytes(source.length())}，可用 ${formatBytes(available)}"
            )
        }
        val documentUri = DocumentsContract.createDocument(
            contentResolver,
            directoryUri,
            mime,
            name
        ) ?: throw IllegalStateException("无法在所选文件夹中创建文件")

        val total = source.length()
        var done = 0L
        var lastEmittedAt = 0L
        emitProgress(0L, total)
        try {
            // 1MB 大块顺序读写，去掉额外一层 Buffered 复制；SAF 复制阶段是
            // 单线程纯 I/O，块越大越接近底层存储吞吐。
            val input = source.inputStream()
            val output = contentResolver.openOutputStream(documentUri, "w")
                ?: throw IllegalStateException("无法写入所选文件夹")
            try {
                val buffer = ByteArray(1024 * 1024)
                while (true) {
                    if (cancelCopy) throw CopyCancelledException()
                    val read = input.read(buffer)
                    if (read <= 0) break
                    output.write(buffer, 0, read)
                    done += read
                    val now = SystemClock.elapsedRealtime()
                    if (now - lastEmittedAt >= COPY_EVENT_INTERVAL_MS) {
                        lastEmittedAt = now
                        emitProgress(done, total)
                    }
                }
                output.flush()
            } finally {
                try {
                    output.close()
                } catch (_: Throwable) {
                }
                try {
                    input.close()
                } catch (_: Throwable) {
                }
            }
            // 只在完整写入并 flush 后发送 100%；失败/取消不会误报完成。
            emitProgress(total, total)
        } catch (error: Throwable) {
            // 只删除 SAF 目标中的半成品；srcPath 是下载成功的内部源文件，
            // 必须保留给“仅重试保存/换目录”，不能在这里删除。
            try {
                DocumentsContract.deleteDocument(contentResolver, documentUri)
            } catch (_: Throwable) {
            }
            throw error
        }

        // createDocument 返回的可能是不带 tree 段的普通 document URI。
        // 后续重启和跨应用分享时，持久化的是 tree 授权；统一改写成
        // buildDocumentUriUsingTree 形式，才能继续复用该授权。
        val sharedUri = try {
            DocumentsContract.buildDocumentUriUsingTree(
                tree,
                DocumentsContract.getDocumentId(documentUri)
            )
        } catch (_: Throwable) {
            documentUri
        }
        return mapOf(
            "uri" to sharedUri.toString(),
            "name" to name
        )
    }

    private fun secretKey(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val alias = "inkfetch_translation_settings_key"
        (store.getEntry(alias, null) as? KeyStore.SecretKeyEntry)?.secretKey?.let {
            return it
        }
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            "AndroidKeyStore"
        )
        generator.init(
            KeyGenParameterSpec.Builder(
                alias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return generator.generateKey()
    }

    /** 用 Android Keystore 中不可导出的 AES-GCM 密钥加密设置 JSON。 */
    private fun protectSecret(plain: String): String {
        if (plain.isEmpty()) return ""
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        val iv = cipher.iv
        val encrypted = cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
        val iv64 = Base64.encodeToString(iv, Base64.NO_WRAP)
        val data64 = Base64.encodeToString(encrypted, Base64.NO_WRAP)
        return "$iv64:$data64"
    }

    private fun unprotectSecret(encoded: String): String {
        if (encoded.isEmpty()) return ""
        val parts = encoded.split(":", limit = 2)
        if (parts.size != 2) throw IllegalArgumentException("密文格式不正确")
        val iv = Base64.decode(parts[0], Base64.DEFAULT)
        val data = Base64.decode(parts[1], Base64.DEFAULT)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, iv))
        return String(cipher.doFinal(data), Charsets.UTF_8)
    }

    /**
     * 查询 SAF tree 所在存储卷的可用空间。
     *
     * 仅对系统“外部存储”提供方（primary 卷）做映射；云盘、U 盘等第三方
     * DocumentsProvider 无法可靠拿到真实容量，返回 null 交给写入时兜底。
     */
    private fun treeAvailableBytes(treeUriString: String): Long? {
        return try {
            val tree = Uri.parse(treeUriString)
            if (tree.authority != "com.android.externalstorage.documents") {
                return null
            }
            val docId = DocumentsContract.getTreeDocumentId(tree)
            val parts = docId.split(":", limit = 2)
            if (parts.getOrNull(0) != "primary") return null
            val relative = parts.getOrNull(1).orEmpty()
            val base = Environment.getExternalStorageDirectory()
            val dir = if (relative.isBlank()) base else File(base, relative)
            val probe = if (dir.exists()) dir else base
            StatFs(probe.path).availableBytes
        } catch (_: Throwable) {
            null
        }
    }

    private fun formatBytes(bytes: Long): String {
        if (bytes < 1024) return "$bytes B"
        val kb = bytes / 1024.0
        if (kb < 1024) return String.format("%.1f KB", kb)
        val mb = kb / 1024.0
        if (mb < 1024) return String.format("%.1f MB", mb)
        return String.format("%.2f GB", mb / 1024.0)
    }

    private fun mimeFor(path: String?, uri: Uri?): String {
        if (uri != null) {
            try {
                contentResolver.getType(uri)?.let { return it }
            } catch (_: Throwable) {
                // 旧 URI 可能已失效；继续按扩展名判断，交给 Intent 尝试。
            }
        }
        val extension = path?.substringAfterLast('.', "") ?: ""
        if (extension.isNotEmpty()) {
            MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(extension.lowercase())
                ?.let { return it }
        }
        return "application/octet-stream"
    }

    /**
     * 用系统浏览器打开一个网址（官网、Release 页面）。
     *
     * 不走 ACTION_SEND 之类的间接方式：直接 ACTION_VIEW 交给默认浏览器，
     * 用户点的是「官网」，就该落在浏览器里。
     */
    private fun openUrl(urlString: String?): Boolean {
        if (urlString.isNullOrEmpty()) return false
        return try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(urlString)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * 默认 installApk 保持 bool 契约；显式 structured=true 或调用
     * installApkDetailed 时返回完整 Map。
     */
    private fun installResultAdapter(
        delegate: MethodChannel.Result,
        structured: Boolean
    ): MethodChannel.Result {
        return object : MethodChannel.Result {
            override fun success(result: Any?) {
                if (structured) {
                    delegate.success(result)
                } else {
                    delegate.success((result as? Map<*, *>)?.get("ok") == true)
                }
            }

            override fun error(code: String, message: String?, details: Any?) {
                delegate.error(code, message, details)
            }

            override fun notImplemented() {
                delegate.notImplemented()
            }
        }
    }

    /**
     * 调起系统 APK 安装器。这里只负责共享文件和打开系统界面，不执行也不
     * 尝试绕过“未知来源”开关或系统安装确认。
     *
     * structured 结果字段：
     * ok / launched / status / needsUnknownSources / message / uri。
     */
    private fun installApk(
        uriString: String?,
        path: String?,
        result: MethodChannel.Result
    ) {
        if (pendingInstallResult != null) {
            result.success(
                installResult(
                    ok = false,
                    launched = false,
                    status = "install_flow_busy",
                    message = "另一个安装授权流程尚未结束"
                )
            )
            return
        }

        val target = try {
            resolveInstallUri(uriString, path)
        } catch (error: Throwable) {
            result.success(
                installResult(
                    ok = false,
                    launched = false,
                    status = "invalid_apk_uri",
                    message = error.message ?: "APK 路径或 content URI 无效"
                )
            )
            return
        }
        if (target == null) {
            result.success(
                installResult(
                    ok = false,
                    launched = false,
                    status = "apk_not_found",
                    message = "找不到待安装的 APK，请确认文件仍存在"
                )
            )
            return
        }

        val installIntent = try {
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(target, MIME_APK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                clipData = ClipData.newUri(contentResolver, "APK", target)
            }
        } catch (error: Throwable) {
            result.success(
                installResult(
                    ok = false,
                    launched = false,
                    status = "apk_not_readable",
                    message = error.message ?: "无法共享 APK 给安装器",
                    uri = target
                )
            )
            return
        }

        val needsUnknownSources = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !canRequestPackageInstalls()
        if (needsUnknownSources) {
            pendingInstallResult = result
            pendingInstallIntent = installIntent
            pendingInstallUri = target
            if (!launchUnknownSourcesSettings()) {
                clearPendingInstall()
                result.success(
                    installResult(
                        ok = false,
                        launched = false,
                        status = "unknown_sources_settings_unavailable",
                        message = "无法打开“安装未知应用”设置，请手动授权后重试",
                        needsUnknownSources = true,
                        uri = target
                    )
                )
            }
            return
        }

        launchApkInstaller(installIntent, target, result)
    }

    private fun canRequestPackageInstalls(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                packageManager.canRequestPackageInstalls()
            } catch (_: Throwable) {
                false
            }
        } else {
            true
        }
    }

    /** 优先直达本应用的“安装未知应用”页，失败时退回系统设置/应用详情。 */
    private fun launchUnknownSourcesSettings(): Boolean {
        val packageUri = Uri.parse("package:$packageName")
        val candidates = mutableListOf<Intent>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            candidates.add(
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, packageUri)
            )
            candidates.add(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES))
        }
        candidates.add(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
        )
        for (intent in candidates) {
            try {
                startActivityForResult(intent, REQUEST_INSTALL_UNKNOWN_SOURCES)
                return true
            } catch (_: Throwable) {
            }
        }
        return false
    }

    private fun handleUnknownSourcesResult() {
        val result = pendingInstallResult ?: return
        val intent = pendingInstallIntent
        val target = pendingInstallUri
        if (!canRequestPackageInstalls()) {
            clearPendingInstall()
            result.success(
                installResult(
                    ok = false,
                    launched = false,
                    status = "unknown_sources_denied",
                    message = "尚未允许墨取安装应用；授权后请再次点击安装",
                    needsUnknownSources = true,
                    uri = target
                )
            )
            return
        }
        if (intent == null || target == null) {
            clearPendingInstall()
            result.success(
                installResult(
                    ok = false,
                    launched = false,
                    status = "install_intent_lost",
                    message = "安装流程已失效，请重新点击安装"
                )
            )
            return
        }
        clearPendingInstall()
        launchApkInstaller(intent, target, result)
    }

    private fun launchApkInstaller(
        intent: Intent,
        target: Uri,
        result: MethodChannel.Result
    ) {
        try {
            // 再确认一次读取授权；直接 Intent 的 flag 已足够覆盖单个安装器，
            // ClipData/显式 grant 则可覆盖系统选择器或中间转发组件。
            prepareExternalReadGrant(intent, target)
            startActivity(intent)
            result.success(
                installResult(
                    ok = true,
                    launched = true,
                    status = "installer_opened",
                    message = "已打开系统安装确认",
                    uri = target
                )
            )
        } catch (error: Throwable) {
            result.success(
                installResult(
                    ok = false,
                    launched = false,
                    status = "installer_launch_failed",
                    message = error.message ?: "无法打开 APK 安装器",
                    uri = target
                )
            )
        }
    }

    private fun installResult(
        ok: Boolean,
        launched: Boolean,
        status: String,
        message: String,
        needsUnknownSources: Boolean = false,
        uri: Uri? = null
    ): Map<String, Any> {
        val values = HashMap<String, Any>()
        values["ok"] = ok
        values["launched"] = launched
        values["status"] = status
        values["message"] = message
        values["needsUnknownSources"] = needsUnknownSources
        if (uri != null) values["uri"] = uri.toString()
        return values
    }

    private fun clearPendingInstall() {
        pendingInstallResult = null
        pendingInstallIntent = null
        pendingInstallUri = null
    }

    private fun resolveInstallUri(uriString: String?, path: String?): Uri? {
        // 真实存在的本地 path 优先，避免旧的 content URI 已失效而本地 APK
        // 仍可安装。FileProvider 覆盖应用私有目录，不暴露任意文件。
        if (!path.isNullOrBlank()) {
            if (path.startsWith("content://", ignoreCase = true)) {
                return normalizeAccessibleContentUri(Uri.parse(path))
            }
            val file = File(path)
            if (file.isFile) {
                try {
                    return FileProvider.getUriForFile(
                        this,
                        "$packageName.fileprovider",
                        file
                    )
                } catch (_: IllegalArgumentException) {
                    // 路径不在 file_paths.xml 覆盖范围内时，继续尝试 uri。
                }
            }
        }

        if (uriString.isNullOrBlank()) return null
        val parsed = Uri.parse(uriString)
        return when (parsed.scheme?.lowercase()) {
            "content" -> parsed
            "file" -> {
                val filePath = parsed.path ?: return null
                fileProviderForPath(filePath, requireFile = true)
            }
            null -> {
                // 兼容把裸路径误传到 uri 参数的调用方。
                fileProviderForPath(uriString, requireFile = true)
            }
            else -> throw IllegalArgumentException("不支持的 URI scheme：${parsed.scheme}")
        }
    }

    private fun fileProviderForPath(path: String, requireFile: Boolean): Uri? {
        val file = File(path)
        if (!file.exists() || (requireFile && !file.isFile)) return null
        return FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            file
        )
    }

    /** 给接收 ACTION_VIEW 的外部应用授予短期只读权限。 */
    private fun prepareExternalReadGrant(intent: Intent, uri: Uri) {
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION
        intent.addFlags(flags)
        if (intent.clipData == null) {
            intent.clipData = ClipData.newUri(contentResolver, "InkFetch file", uri)
        }
        try {
            val handlers = packageManager.queryIntentActivities(
                intent,
                PackageManager.MATCH_DEFAULT_ONLY
            )
            for (handler in handlers) {
                val packageName = handler.activityInfo?.packageName ?: continue
                try {
                    grantUriPermission(packageName, uri, flags)
                } catch (_: Throwable) {
                    // 某些 DocumentsProvider 不接受显式 grant；Intent flag
                    // 和 ClipData 仍会在 startActivity 时由系统处理。
                }
            }
        } catch (_: Throwable) {
        }
    }

    private fun persistedTreeFlags(tree: Uri): Int {
        val read = Intent.FLAG_GRANT_READ_URI_PERMISSION
        val write = Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        return contentResolver.persistedUriPermissions
            .filter { it.uri == tree }
            .fold(0) { flags, permission ->
                flags or
                    (if (permission.isReadPermission) read else 0) or
                    (if (permission.isWritePermission) write else 0)
            }
    }

    /** 老版本可能只保存了 URI 却没完成持久化；在仍有临时授权时补做一次。 */
    private fun ensureTreePermission(tree: Uri, requireWrite: Boolean): Int {
        val read = Intent.FLAG_GRANT_READ_URI_PERMISSION
        val write = Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        val required = read or if (requireWrite) write else 0
        val existing = persistedTreeFlags(tree)
        if (existing and required == required) return existing

        for (flags in listOf(read or write, read)) {
            if (persistedTreeFlags(tree) and required == required) break
            try {
                contentResolver.takePersistableUriPermission(tree, flags)
            } catch (_: Throwable) {
            }
        }
        return persistedTreeFlags(tree)
    }

    /**
     * 旧版本保存的可能是 /document/... 而非 /tree/.../document/...。
     * 若它位于某个已持久化 tree 下，改写成带 tree 段的 URI，外部应用
     * 才能复用我们获得的持久化授权。
     */
    private fun normalizeAccessibleContentUri(uri: Uri): Uri {
        if (uri.scheme?.lowercase() != "content") return uri
        val authority = uri.authority ?: return uri

        // 新 URI 已带 tree 段；顺手补做历史缺失的持久化授权。
        try {
            val treeId = DocumentsContract.getTreeDocumentId(uri)
            val tree = DocumentsContract.buildTreeDocumentUri(authority, treeId)
            ensureTreePermission(tree, requireWrite = false)
            return uri
        } catch (_: Throwable) {
        }

        val documentId = try {
            DocumentsContract.getDocumentId(uri)
        } catch (_: Throwable) {
            return uri
        }
        for (permission in contentResolver.persistedUriPermissions) {
            if (!permission.isReadPermission || permission.uri.authority != authority) {
                continue
            }
            val tree = permission.uri
            val treeId = try {
                DocumentsContract.getTreeDocumentId(tree)
            } catch (_: Throwable) {
                continue
            }
            if (documentId == treeId || documentId.startsWith("$treeId/")) {
                return try {
                    DocumentsContract.buildDocumentUriUsingTree(tree, documentId)
                } catch (_: Throwable) {
                    continue
                }
            }
        }
        return uri
    }

    private fun openFile(uriString: String?, path: String?): Boolean {
        val targets = linkedSetOf<Uri>()
        if (!uriString.isNullOrBlank()) {
            try {
                val uri = Uri.parse(uriString)
                when (uri.scheme?.lowercase()) {
                    "content" -> targets.add(normalizeAccessibleContentUri(uri))
                    "file" -> uri.path?.let { filePath ->
                        fileProviderForPath(filePath, requireFile = true)
                            ?.let { targets.add(it) }
                    }
                    null -> fileProviderForPath(uriString, requireFile = true)
                        ?.let { targets.add(it) }
                }
            } catch (_: Throwable) {
            }
        }
        if (!path.isNullOrBlank()) {
            try {
                fileProviderForPath(path, requireFile = true)
                    ?.let { targets.add(it) }
            } catch (_: Throwable) {
            }
        }

        for (target in targets) {
            try {
                val intent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(target, mimeFor(path, target))
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                prepareExternalReadGrant(intent, target)
                startActivity(intent)
                return true
            } catch (_: Throwable) {
                // content URI 失效时继续尝试仍存在的本地 path。
            }
        }
        return false
    }

    private fun openFolder(treeUriString: String?, path: String?): Boolean {
        if (!treeUriString.isNullOrBlank()) {
            val tree = Uri.parse(treeUriString)
            // 不强制要求 write：只是查看目录时，历史上仅持久化读授权也可用。
            ensureTreePermission(tree, requireWrite = false)
            val candidates = mutableListOf<Uri>()
            try {
                val docId = DocumentsContract.getTreeDocumentId(tree)
                candidates.add(DocumentsContract.buildDocumentUriUsingTree(tree, docId))
            } catch (_: Throwable) {
            }
            candidates.add(tree)
            for (candidate in candidates) {
                try {
                    val intent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(candidate, MIME_DIRECTORY)
                        addFlags(
                            Intent.FLAG_ACTIVITY_NEW_TASK or
                                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                        )
                    }
                    prepareExternalReadGrant(intent, candidate)
                    startActivity(intent)
                    return true
                } catch (_: Throwable) {
                }
            }
        }
        if (path.isNullOrBlank()) return false
        return try {
            val file = File(path)
            val directory = if (file.isFile) file.parentFile else file
            if (directory == null || !directory.isDirectory) return false
            val uri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                directory
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, MIME_DIRECTORY)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            prepareExternalReadGrant(intent, uri)
            startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    override fun onDestroy() {
        // 未知来源设置页期间若 Activity 被系统销毁，不能让 Dart 的 Future
        // 永远挂起；正常返回时 pending 已经清空。
        pendingInstallResult?.success(
            installResult(
                ok = false,
                launched = false,
                status = "install_flow_cancelled",
                message = "安装授权流程已结束，请重新点击安装",
                needsUnknownSources = true,
                uri = pendingInstallUri
            )
        )
        clearPendingInstall()
        super.onDestroy()
    }
}

class CopyCancelledException : Exception("已取消复制")
