package com.leadaxe.lxbox.vpn

/**
 * Конфиг ядра и подписи уведомления на сервисной стороне (`:bg`).
 *
 * §747 — файл пишет сторона окна ([ConfigFile], атомарно) и сообщает об этом
 * вызовом «конфиг сохранён» ([invalidate]); здесь — кэш прочитанного текста
 * для читателей сервиса (`BoxService`, Taildrop, AppFunctions). Подписи
 * уведомления живут в памяти `:bg`: окно шлёт их вызовом, сервис читает.
 */
object ConfigManager {
    @Volatile
    var notificationTitle: String = "L×Box"
        private set

    // §123 — подтекст уведомления (тег активной ноды / route.final). Пустая
    // строка = native сам подставит статусный fallback ("Connected").
    @Volatile
    var notificationText: String = ""
        private set

    /// Кэш вместе с поколением файла, при котором он прочитан.
    private class Cached(val generation: Long, val text: String)

    @Volatile
    private var cached: Cached? = null

    /// Временная конфигурация диагностической сессии. Живёт только в :bg:
    /// не записывается в ConfigFile и исчезает при завершении процесса.
    /// sessionId не позволяет старой UI-сессии очистить более новую.
    private data class TemporaryConfig(val sessionId: String, val text: String)

    @Volatile
    private var temporaryConfig: TemporaryConfig? = null

    /// Растёт на каждое «конфиг сохранён». Чтение, начатое до записи, кладёт
    /// в кэш только своё поколение: иначе прочитанный до записи старый текст
    /// ложился в кэш после [invalidate] и жил до следующего сохранения —
    /// старт ядра брал конфиг с уже выключенным узлом (задача 818, эмулятор
    /// 21.12: при параллельном чтении во время массовой проверки узлов).
    private val generation = java.util.concurrent.atomic.AtomicLong()

    fun load(): String {
        temporaryConfig?.let { return it.text }
        val gen = generation.get()
        cached?.let { if (it.generation == gen) return it.text }
        val content = ConfigFile.read(BoxApplication.application) ?: return "{}"
        synchronized(this) {
            if (generation.get() == gen) cached = Cached(gen, content)
        }
        return content
    }

    /// Установить конфигурацию только в памяти сервисного процесса.
    /// Ограничение размера защищает Binder/codec и ядро от случайной передачи файла.
    @Synchronized
    fun setTemporary(sessionId: String, text: String): Boolean {
        if (sessionId.isBlank() || sessionId.length > 128) return false
        if (text.isBlank() || text.length > 8 * 1024 * 1024) return false
        val root = runCatching { org.json.JSONObject(text) }.getOrNull() ?: return false
        if (root.optJSONArray("outbounds") == null) return false
        temporaryConfig = TemporaryConfig(sessionId, text)
        return true
    }

    /// Очистить только конфигурацию, принадлежащую указанной сессии.
    @Synchronized
    fun clearTemporary(sessionId: String): Boolean {
        val current = temporaryConfig ?: return true
        if (sessionId.isBlank() || current.sessionId != sessionId) return false
        temporaryConfig = null
        return true
    }

    fun hasTemporary(): Boolean = temporaryConfig != null

    /// Service teardown is a hard boundary for a diagnostic session.
    /// A later VPN start must never inherit an abandoned candidate config.
    @Synchronized
    fun clearTemporaryOnServiceDestroy() {
        temporaryConfig = null
    }

    /// Файл переписан стороной окна — следующий [load] читает с диска.
    fun invalidate() {
        synchronized(this) {
            generation.incrementAndGet()
            cached = null
        }
    }

    fun setNotificationTitle(title: String) {
        notificationTitle = title
    }

    fun setNotificationText(text: String) {
        notificationText = text
    }
}
