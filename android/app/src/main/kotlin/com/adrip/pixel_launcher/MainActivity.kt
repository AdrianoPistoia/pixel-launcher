package com.adrip.pixel_launcher

import android.accessibilityservice.AccessibilityService
import android.appwidget.AppWidgetHost
import android.appwidget.AppWidgetHostView
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.os.Build
import android.os.Bundle
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.speech.tts.TextToSpeech
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.File
import java.util.Locale

@Volatile private var autoAbierto = false

class MainActivity : FlutterActivity() {
    private var chan: MethodChannel? = null
    private val writer = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val streams = java.util.concurrent.ConcurrentHashMap<String, com.adrip.pixel_launcher.shell.ShellStream>()
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var ttsRate = 1f
    private var ttsQueued: String? = null // lo pedido mientras el motor arrancaba
    @Volatile private var sysSpeaking = false // el TTS del sistema está hablando (para que el micrófono del modo conversacional no se oiga)

    private var ttsLang = "es"
    private fun applyTtsLang() {
        val l = if (ttsLang == "en") Locale.US else Locale("es", "AR")
        if (tts?.isLanguageAvailable(l)?.let { it < TextToSpeech.LANG_AVAILABLE } != false) tts?.language = Locale(ttsLang) else tts?.language = l
    }

    private fun ttsSpeak(text: String, speed: Float = 1f, lang: String = "es") {
        ttsRate = speed
        if (lang != ttsLang) { ttsLang = lang; if (ttsReady) applyTtsLang() }
        tts?.setSpeechRate(speed)
        val t = tts
        if (t == null) {
            ttsQueued = text
            tts = TextToSpeech(applicationContext) { status ->
                ttsReady = status == TextToSpeech.SUCCESS
                tts?.setOnUtteranceProgressListener(object : android.speech.tts.UtteranceProgressListener() {
                    override fun onStart(id: String?) { sysSpeaking = true }
                    override fun onDone(id: String?) { sysSpeaking = false }
                    @Deprecated("Deprecated in Java") override fun onError(id: String?) { sysSpeaking = false }
                    override fun onStop(id: String?, interrupted: Boolean) { sysSpeaking = false }
                })
                if (ttsReady) {
                    applyTtsLang()
                    tts?.setSpeechRate(ttsRate)
                    ttsQueued?.let { tts?.speak(it, TextToSpeech.QUEUE_FLUSH, null, "pixel") }
                }
                ttsQueued = null
            }
        } else if (ttsReady) {
            t.speak(text, TextToSpeech.QUEUE_ADD, null, "pixel")
        } else {
            ttsQueued = text
        }
    }

    private var pending: MethodChannel.Result? = null // un selector o pedido de borrado a la vez
    private val host by lazy { AppWidgetHost(applicationContext, 1024) }
    private var widgetId = 0 // el widget que se está eligiendo

    // los widgets se actualizan solo mientras el launcher está a la vista
    override fun onStart() {
        super.onStart()
        host.startListening()
    }

    override fun onStop() {
        super.onStop()
        runCatching { host.stopListening() }
    }

    private var sttPerm: (() -> Unit)? = null
    private var sttDenied: (() -> Unit)? = null

    private fun await(result: MethodChannel.Result) {
        pending?.success(null)
        pending = result
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        // Widget de Android dentro de Flutter; avisa su tamaño para que el widget elija su diseño.
        engine.platformViewsController.registry.registerViewFactory(
            "pixel_launcher/widget",
            object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
                override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
                    val id = args as Int
                    val view = host.createView(context, id, AppWidgetManager.getInstance(context).getAppWidgetInfo(id))
                    view.addOnLayoutChangeListener { v, l, t, r, b, oldL, oldT, oldR, oldB ->
                        if (r - l == oldR - oldL && b - t == oldB - oldT) return@addOnLayoutChangeListener
                        val d = v.resources.displayMetrics.density
                        val w = ((r - l) / d).toInt()
                        val h = ((b - t) / d).toInt()
                        @Suppress("DEPRECATION")
                        (v as AppWidgetHostView).updateAppWidgetSize(Bundle(), w, h, w, h)
                    }
                    return object : PlatformView {
                        override fun getView() = view
                        override fun dispose() {}
                    }
                }
            },
        )
        SttMic.ttsBusy = { sysSpeaking || SherpaTts.busy() }
        chan = MethodChannel(engine.dartExecutor.binaryMessenger, "pixel_launcher")
        chan!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "ttsSpeak" -> { ttsSpeak(call.argument<String>("text") ?: "", (call.argument<Double>("speed") ?: 1.0).toFloat(), call.argument<String>("lang") ?: "es"); result.success(null) }
                "ttsStop" -> { tts?.stop(); ttsQueued = null; SherpaTts.stop(); result.success(null) }
                "extDir" -> result.success(getExternalFilesDir(null)?.absolutePath)
                // Voz a texto: graba (pide el permiso si falta) y avisa por "sttEvent" (level / speech / end).
                "sttStart" -> {
                    val stream = call.argument<Boolean>("stream") == true
                    val port = call.argument<Int>("port") ?: 5701
                    val lang = call.argument<String>("lang") ?: "es"
                    val local = call.argument<Boolean>("local") == true // Vosk/Parakeet: se guarda un WAV y Dart lo transcribe en el shell
                    // modo continuo: cada trozo se transcribe (uno por vez, en orden) mientras la grabación sigue
                    val onChunk: ((ShortArray) -> Unit)? = if (!stream) null else { audio ->
                        writer.execute {
                            val r = try {
                                if (local) SttMic.saveWav(java.io.File(getExternalFilesDir(null), "stt"), audio) else SttMic.transcribe(port, lang, audio, 20000)
                            } catch (e: Exception) { mapOf("error" to (e.message ?: e.toString())) }
                            runOnUiThread { chan?.invokeMethod("sttEvent", mapOf("type" to "chunk") + r) }
                        }
                    }
                    val go = {
                        SttMic.paused = false
                        val e = SttMic.start({ k, v -> runOnUiThread { chan?.invokeMethod("sttEvent", mapOf("type" to k, "v" to v)) } }, onChunk)
                        result.success(e)
                    }
                    if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) go()
                    else { sttPerm = go; sttDenied = { result.success("permiso de micrófono denegado") }; requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 77) }
                }
                // Corta la grabación y transcribe en el servidor del NPU: {text, tiempos} | {error} | {text: ""} sin voz.
                "sttFinish" -> {
                    val port = call.argument<Int>("port") ?: 5701
                    val lang = call.argument<String>("lang") ?: "es"
                    val wait = call.argument<Int>("waitMs") ?: 20000
                    val local = call.argument<Boolean>("local") == true
                    val audio = SttMic.finish()
                    if (audio == null) result.success(mapOf("text" to "", "noSpeech" to true))
                    else writer.execute {
                        val r = try {
                            if (local) SttMic.saveWav(java.io.File(getExternalFilesDir(null), "stt"), audio) else SttMic.transcribe(port, lang, audio, wait)
                        } catch (e: Exception) { mapOf("error" to (e.message ?: e.toString())) }
                        runOnUiThread { result.success(r) }
                    }
                }
                "sttFlush" -> { SttMic.flushReq = true; result.success(null) }
                "sttPause" -> { SttMic.paused = call.argument<Boolean>("paused") == true; result.success(null) }
                "sttCancel" -> { SttMic.finish(); result.success(null) }
                "ttsModels" -> result.success(SherpaTts.models(this))
                // Habla con un modelo neuronal; responde al terminar con las métricas (o {error}).
                "ttsSherpa" -> {
                    val text = call.argument<String>("text") ?: ""
                    SherpaTts.speak(this, call.argument<String>("model") ?: "", text, (call.argument<Double>("speed") ?: 1.0).toFloat(), call.argument<String>("lang") ?: "es") { m ->
                        runOnUiThread { result.success(m) }
                    }
                }
                // Selector de imágenes del sistema (sin permisos). Devuelve [{path, uri}]: path es una copia
                // propia para mostrarla, uri la original (para poder borrarla del teléfono).
                "pickImages" -> {
                    await(result)
                    startActivityForResult(
                        Intent(Intent.ACTION_OPEN_DOCUMENT)
                            .addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("image/*")
                            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true),
                        PICK_IMAGES,
                    )
                }
                // Selector de archivos del sistema (cualquier tipo, sin permisos) para adjuntar a Claude.
                // Devuelve [{path, name, mime, size}]: copias en la carpeta de la app (se borran al mandarlas).
                "pickFiles" -> {
                    await(result)
                    startActivityForResult(
                        Intent(Intent.ACTION_OPEN_DOCUMENT)
                            .addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("*/*")
                            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true),
                        PICK_FILES,
                    )
                }
                // Borra la original del teléfono. Devuelve true si se borró.
                "deleteImage" -> {
                    val uri = Uri.parse(call.argument<String>("uri"))
                    val media = if (Build.VERSION.SDK_INT >= 30) runCatching { MediaStore.getMediaUri(this, uri) }.getOrNull() else null
                    if (media != null && Build.VERSION.SDK_INT >= 30) {
                        // Android 11+: el sistema pide confirmación
                        await(result)
                        startIntentSenderForResult(
                            MediaStore.createDeleteRequest(contentResolver, listOf(media)).intentSender,
                            DELETE_IMAGE, null, 0, 0, 0,
                        )
                    } else {
                        result.success(runCatching { DocumentsContract.deleteDocument(contentResolver, uri) }.getOrDefault(false))
                    }
                }
                // Apaga o reinicia. Con root, directo ("root"); si no, abre el menú de apagado de Android
                // con el servicio de accesibilidad ("dialog"); si no está activado, "none".
                "power" -> {
                    val cmd = if (call.argument<String>("action") == "reboot") "svc power reboot" else "svc power shutdown"
                    Thread {
                        val rooted = runCatching { Runtime.getRuntime().exec(arrayOf("su", "-c", cmd)).waitFor() == 0 }
                            .getOrDefault(false)
                        runOnUiThread {
                            result.success(
                                when {
                                    rooted -> "root"
                                    PowerService.instance?.performGlobalAction(AccessibilityService.GLOBAL_ACTION_POWER_DIALOG) == true -> "dialog"
                                    else -> "none"
                                },
                            )
                        }
                    }.start()
                }
                // Selector de widgets del sistema (y su configuración, si tiene). Devuelve el id o null.
                "pickWidget" -> {
                    await(result)
                    widgetId = host.allocateAppWidgetId()
                    runCatching {
                        startActivityForResult(
                            Intent(AppWidgetManager.ACTION_APPWIDGET_PICK).putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId),
                            PICK_WIDGET,
                        )
                    }.onFailure { widgetDone(false) }
                }
                "deleteWidget" -> {
                    host.deleteAppWidgetId(call.argument<Int>("id")!!)
                    result.success(null)
                }
                // Carpeta de caché real del launcher (la única que el FileProvider comparte; systemTemp de Dart es code_cache)
                "cacheDir" -> result.success(cacheDir.absolutePath)
                // Miniatura PNG de la primera página de un PDF o del primer cuadro de un video. Devuelve la ruta o null.
                "thumb" -> {
                    val path = call.argument<String>("path")!!
                    val out = call.argument<String>("out")!!
                    Thread {
                        val ok = runCatching {
                            val bmp: Bitmap? = if (path.endsWith(".pdf", true)) {
                                val pfd = ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)
                                val r = PdfRenderer(pfd)
                                try {
                                    val p = r.openPage(0)
                                    try {
                                        val w = 600
                                        Bitmap.createBitmap(w, (w * p.height / p.width.toFloat()).toInt(), Bitmap.Config.ARGB_8888).also {
                                            it.eraseColor(Color.WHITE)
                                            p.render(it, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                        }
                                    } finally { p.close() }
                                } finally { r.close(); pfd.close() }
                            } else {
                                val m = MediaMetadataRetriever()
                                try { m.setDataSource(path); m.getFrameAtTime(0) } finally { m.release() }
                            }
                            bmp?.let { b -> File(out).outputStream().use { b.compress(Bitmap.CompressFormat.PNG, 100, it) }; true } ?: false
                        }.getOrDefault(false)
                        runOnUiThread { result.success(if (ok) out else null) }
                    }.start()
                }
                // Apps que saben abrir este archivo (ACTION_VIEW): [{pkg, label}]
                "appsFor" -> {
                    val i = viewIntent(call.argument<String>("path")!!)
                    result.success(
                        packageManager.queryIntentActivities(i, 0)
                            .distinctBy { it.activityInfo.packageName }
                            .map { mapOf("pkg" to it.activityInfo.packageName, "label" to it.loadLabel(packageManager).toString()) },
                    )
                }
                // Apps que abren una extensión (sin archivo real): [{pkg, label}]
                "appsForExt" -> {
                    val ext = call.argument<String>("ext")!!
                    result.success(appsViewing(ext))
                }
                // Instalador de paquetes del sistema. null = no se pudo saber
                "installerPkg" -> {
                    val l = appsViewing("apk").map { it["pkg"]!! }
                    result.success(l.firstOrNull { it.contains("packageinstaller") } ?: l.firstOrNull())
                }
                // Abre un archivo (copia en el caché del launcher) con [pkg], o con lo que elija el sistema. null = ok
                "openFile" -> result.success(
                    runCatching {
                        val i = viewIntent(call.argument<String>("path")!!)
                        call.argument<String>("pkg")?.let { i.setPackage(it) }
                        startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        null
                    }.getOrElse { it.message ?: "no se pudo abrir" },
                )
                // Abre la app Descargas (por si el shell propio no está para lanzar el instalador). null = ok
                "openDownloads" -> result.success(
                    runCatching {
                        startActivity(Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        null
                    }.getOrElse { it.message ?: "no se pudo abrir" },
                )
                // Vuelve al launcher tras abrir otra app (Android 10+ restringe arrancar servicios desde atrás)
                "toFront" -> {
                    startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT))
                    result.success(null)
                }
                // Procesos largos por el server propio (modo stream): streamOpen{id,cmd} y las tramas vuelven a Dart
                // como chan.invokeMethod("stream", {id, kind: O|E|X, data: bytes, code}).
                "streamOpen" -> {
                    val id = call.argument<String>("id")!!
                    val cmd = call.argument<String>("cmd")!!
                    Thread {
                        val st = runCatching {
                            val c = com.adrip.pixel_launcher.shell.Auto.client(this)
                                ?: throw NoShell("Shell propio sin configurar: andá a SYS > SHELL PROPIO")
                            val line = if ('\n' in cmd) "eval \"\$(echo ${android.util.Base64.encodeToString(cmd.toByteArray(), android.util.Base64.NO_WRAP)} | base64 -d)\"" else cmd
                            c.stream(line)
                        }
                        runOnUiThread { st.fold({ result.success(true) }, { result.error("stream", it.message, null) }) }
                        val stream = st.getOrNull() ?: return@Thread
                        streams[id] = stream
                        var code = -1
                        runCatching {
                            while (true) {
                                val f = stream.next() ?: break
                                if (f.kind == 'X') { code = f.code; break }
                                runOnUiThread { chan?.invokeMethod("stream", mapOf("id" to id, "kind" to f.kind.toString(), "data" to f.data)) }
                            }
                        }
                        streams.remove(id)
                        runCatching { stream.close() }
                        runOnUiThread { chan?.invokeMethod("stream", mapOf("id" to id, "kind" to "X", "code" to code)) }
                    }.start()
                }
                "streamWrite" -> {
                    val s = streams[call.argument<String>("id")!!]
                    val b = call.argument<ByteArray>("data")!!
                    writer.execute { runCatching { s?.write(b) } } // un solo hilo: las escrituras salen en orden
                    result.success(s != null)
                }
                "streamKill" -> {
                    val s = streams.remove(call.argument<String>("id")!!)
                    Thread { runCatching { s?.close() } }.start() // el server mata el proceso al perder la conexión
                    result.success(s != null)
                }
                // Comando como usuario shell (uid 2000): por el server propio. Devuelve {code, out, err}.
                "shell" -> {
                    val cmd = call.argument<String>("cmd")!!
                    Thread {
                        val out = runCatching { shellAuto(cmd) }
                        runOnUiThread {
                            out.fold(
                                { result.success(it) },
                                { result.error(if (it is NoShell) "no-shell" else "shell", it.message, null) },
                            )
                        }
                    }.start()
                }
                // {backend: server|none, serverAlive, paired, secureSettings}
                "shellStatus" -> Thread {
                    val st = runCatching {
                        val info = com.adrip.pixel_launcher.shell.Auto.client(this)?.info()
                        val alive = info != null
                        mapOf(
                            "backend" to if (alive) "server" else "none",
                            "serverAlive" to alive,
                            "uid" to info?.uid,
                            "pid" to info?.pid,
                            "paired" to File(filesDir, "adb.key").exists(),
                            "secureSettings" to (checkSelfPermission(android.Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED),
                        )
                    }
                    runOnUiThread { st.fold({ result.success(it) }, { result.error("shellStatus", it.message, null) }) }
                }.start()
                // Emparejado (sin UI todavía): arranca PairService en modo pair; la notificación pide el código.
                "shellPair" -> result.success(
                    runCatching {
                        startForegroundService(Intent(this, com.adrip.pixel_launcher.shell.PairService::class.java).putExtra("mode", "pair"))
                        null
                    }.getOrElse { it.message ?: "no se pudo iniciar PairService" },
                )
                // Abre Ajustes de depuración inalámbrica (resalta el toggle). null = ok
                "shellSettings" -> result.success(
                    runCatching {
                        startActivity(
                            Intent(android.provider.Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)
                                .putExtra(":settings:fragment_args_key", "toggle_adb_wireless")
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                        null
                    }.getOrElse { it.message ?: "no se pudo abrir Ajustes" },
                )
                // Apaga el server propio (__quit__). true si contestó bye.
                "shellStop" -> Thread {
                    val ok = runCatching { com.adrip.pixel_launcher.shell.Auto.client(this)?.quit() == true }
                    runOnUiThread { ok.fold({ result.success(it) }, { result.error("shellStop", it.message, null) }) }
                }.start()
                // POST_NOTIFICATIONS (Android 13+): true si está concedido
                "notifPermission" -> {
                    if (checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
                        result.success(true)
                    } else {
                        await(result)
                        requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), NOTIF_PERMISSION)
                    }
                }
                // Lanza o actualiza el server por ADB. true si quedó vivo.
                "shellStart" -> Thread {
                    val ok = runCatching { com.adrip.pixel_launcher.shell.Auto.run(this, "canal") }
                    runOnUiThread { ok.fold({ result.success(it) }, { result.error("shellStart", it.message, null) }) }
                }.start()
                // Con Claude trabajando, servicio en primer plano: si Android mata al launcher, muere el MCP
                // (permisos) y el turno se queda sin poder usar tools.
                "keepAlive" -> {
                    val i = Intent(this, KeepAlive::class.java)
                    runCatching {
                        when {
                            call.arguments != true -> stopService(i)
                            Build.VERSION.SDK_INT >= 26 -> startForegroundService(i)
                            else -> startService(i)
                        }
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    @Deprecated("startActivityForResult alcanza para un selector a la vez")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == PICK_WIDGET && resultCode == RESULT_OK) {
            val info = AppWidgetManager.getInstance(this).getAppWidgetInfo(widgetId)
            if (info?.configure != null) {
                runCatching { host.startAppWidgetConfigureActivityForResult(this, widgetId, 0, CONFIGURE_WIDGET, null) }
                    .onFailure { widgetDone(false) }
                return
            }
        }
        if (requestCode == PICK_WIDGET || requestCode == CONFIGURE_WIDGET) return widgetDone(resultCode == RESULT_OK)
        if (requestCode != PICK_IMAGES && requestCode != DELETE_IMAGE && requestCode != PICK_FILES) return
        val result = pending ?: return
        pending = null
        if (requestCode == PICK_FILES) {
            val clip = data?.clipData
            val uris = if (clip != null) (0 until clip.itemCount).map { clip.getItemAt(it).uri } else listOfNotNull(data?.data)
            Thread {
                val dir = File(filesDir, "attachments").apply { mkdirs() }
                val files = uris.mapNotNull { uri ->
                    runCatching {
                        var name = "archivo"
                        var size = 0L
                        contentResolver.query(uri, null, null, null, null)?.use { c ->
                            if (c.moveToFirst()) {
                                c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let { name = c.getString(it) }
                                c.getColumnIndex(android.provider.OpenableColumns.SIZE).takeIf { it >= 0 }?.let { size = c.getLong(it) }
                            }
                        }
                        val f = File(dir, "${System.nanoTime()}")
                        contentResolver.openInputStream(uri)!!.use { input -> f.outputStream().use { input.copyTo(it) } }
                        mapOf("path" to f.path, "name" to name, "mime" to (contentResolver.getType(uri) ?: ""), "size" to f.length())
                    }.getOrNull()
                }
                runOnUiThread { result.success(files) }
            }.start()
            return
        }
        if (requestCode == DELETE_IMAGE) {
            result.success(resultCode == RESULT_OK)
            return
        }
        val clip = data?.clipData
        val uris = if (clip != null) (0 until clip.itemCount).map { clip.getItemAt(it).uri } else listOfNotNull(data?.data)
        for (uri in uris) {
            // que el permiso sobreviva al reinicio, para poder borrarla después
            runCatching {
                contentResolver.takePersistableUriPermission(
                    uri, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            }
        }
        // se copian a la carpeta de la app: así se muestran aunque se pierda el permiso del URI
        Thread {
            val dir = File(filesDir, "photos").apply { mkdirs() }
            val photos = uris.mapNotNull { uri ->
                runCatching {
                    val f = File(dir, "${System.nanoTime()}")
                    contentResolver.openInputStream(uri)!!.use { input -> f.outputStream().use { input.copyTo(it) } }
                    mapOf("path" to f.path, "uri" to uri.toString())
                }.getOrNull()
            }
            runOnUiThread { result.success(photos) }
        }.start()
    }

    private fun appsViewing(ext: String): List<Map<String, String>> {
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext.lowercase()) ?: "*/*"
        val i = Intent(Intent.ACTION_VIEW).setDataAndType(Uri.parse("content://$packageName.files/x.$ext"), mime)
        return packageManager.queryIntentActivities(i, 0)
            .distinctBy { it.activityInfo.packageName }
            .map { mapOf("pkg" to it.activityInfo.packageName, "label" to it.loadLabel(packageManager).toString()) }
    }

    private fun viewIntent(path: String): Intent {
        val f = File(path)
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(f.extension.lowercase()) ?: "*/*"
        return Intent(Intent.ACTION_VIEW)
            .setDataAndType(FileProvider.getUriForFile(this, "$packageName.files", f), mime)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Plan B del reinicio: BOOT_COMPLETED no llega en este teléfono (medido, hito 6). El launcher se abre siempre
        // tras el boot, así que al abrir (una vez por proceso) relanza el server si hay clave ADB y no vive.
        if (!autoAbierto) {
            autoAbierto = true
            if (java.io.File(filesDir, "adb.key").exists()) {
                val ctx = applicationContext
                Thread { runCatching { com.adrip.pixel_launcher.shell.Auto.run(ctx, "abrir") } }.start()
            }
        }
    }

    override fun onDestroy() {
        tts?.shutdown()
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 77) { // micrófono (voz a texto)
            val ok = grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED
            (if (ok) sttPerm else sttDenied)?.invoke(); sttPerm = null; sttDenied = null
            return
        }
        if (requestCode != NOTIF_PERMISSION) return
        pending?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        pending = null
    }

    private class NoShell(msg: String) : Exception(msg)

    /** Comando por el server propio (uid 2000). Sin server, NoShell. */
    private fun shellAuto(cmd: String): Map<String, Any> {
        val c = com.adrip.pixel_launcher.shell.Auto.client(this)
            ?: throw NoShell("Shell propio sin configurar: andá a SYS > SHELL PROPIO")
        // el protocolo del server es de una línea: los saltos van codificados y se evalúan igual que `sh -c`
        val line = if ('\n' in cmd) {
            "eval \"\$(echo ${android.util.Base64.encodeToString(cmd.toByteArray(), android.util.Base64.NO_WRAP)} | base64 -d)\""
        } else cmd
        val r = runCatching { c.exec(line) }.getOrElse {
            throw NoShell("Server propio caído (${it.message}): andá a SYS > SHELL PROPIO")
        }
        return mapOf("code" to r.code, "out" to r.out, "err" to r.err)
    }

    private fun widgetDone(ok: Boolean) {
        if (!ok) host.deleteAppWidgetId(widgetId)
        pending?.success(if (ok) widgetId else null)
        pending = null
    }

    companion object {
        const val PICK_IMAGES = 1
        const val DELETE_IMAGE = 2
        const val PICK_FILES = 7
        const val PICK_WIDGET = 3
        const val CONFIGURE_WIDGET = 4
        const val NOTIF_PERMISSION = 7
    }
}

/** Solo sube la prioridad del proceso (y muestra el aviso) mientras Claude tiene un turno en curso. */
class KeepAlive : android.app.Service() {
    override fun onBind(intent: Intent?): android.os.IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val n = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(android.app.NotificationManager::class.java).createNotificationChannel(
                android.app.NotificationChannel("claude", "Claude trabajando", android.app.NotificationManager.IMPORTANCE_LOW),
            )
            android.app.Notification.Builder(this, "claude")
        } else {
            @Suppress("DEPRECATION") android.app.Notification.Builder(this)
        }.setSmallIcon(R.mipmap.ic_launcher).setContentTitle("Claude está trabajando").setOngoing(true).build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(1, n, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(1, n)
        }
        return START_NOT_STICKY
    }
}
