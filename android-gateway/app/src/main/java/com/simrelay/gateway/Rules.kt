package com.simrelay.gateway

/**
 * v1.5.0 pure decision logic (no Android deps) — unit-tested in CI.
 * Mirrored where needed in ios-client/lib/sim_protocol.dart.
 * Smart rules, spam filter, T9, recording mix, alerts, shop queue.
 */
object Rules {
    fun digits(n: String) = n.filter { it.isDigit() }

    /** Same subscriber: both full numbers, last 10 digits agree
     *  (03xx local vs +92 3xx international). Short numbers never match. */
    fun sameNumber(a: String, b: String): Boolean {
        val da = digits(a); val db = digits(b)
        return da.length >= 10 && db.length >= 10 && da.takeLast(10) == db.takeLast(10)
    }
    fun isVip(number: String, vips: List<String>): Boolean =
        number.isNotBlank() && vips.any { sameNumber(it, number) || digits(it) == digits(number) && digits(number).length >= 7 }

    /** Silent-hours window in minutes-of-day; wraps past midnight
     *  (e.g. 22:00 -> 07:00). Equal start/end = disabled window. */
    fun inSilentHours(nowMin: Int, startMin: Int, endMin: Int, enabled: Boolean): Boolean {
        if (!enabled || startMin == endMin) return false
        val now = ((nowMin % 1440) + 1440) % 1440
        return if (startMin < endMin) now in startMin until endMin
               else now >= startMin || now < endMin
    }

    /** Ring suppression: silent hours suppress everyone except VIPs. */
    fun suppressRing(number: String, vips: List<String>, silentNow: Boolean): Boolean =
        silentNow && !isVip(number, vips)

    data class ReplyDecision(val send: Boolean, val reason: String)

    /**
     * Auto-reply SMS decision. Never replies to: VIPs (they can ring /
     * call-wait), blocked numbers, alphanumeric/short senders (OTP and
     * bank short codes must never get an auto-reply), or the same
     * number twice inside the cooldown.
     */
    fun autoReply(number: String, vips: List<String>, blocked: Boolean,
                  busyEnabled: Boolean, silentEnabled: Boolean,
                  inCall: Boolean, silentNow: Boolean,
                  lastReplyAt: Long, now: Long, cooldownMs: Long): ReplyDecision {
        val d = digits(number)
        if (d.length < 7) return ReplyDecision(false, "short/alphanumeric sender")
        if (blocked) return ReplyDecision(false, "blocked")
        if (isVip(number, vips)) return ReplyDecision(false, "VIP exempt")
        val trigger = when {
            inCall && busyEnabled -> "busy"
            silentNow && silentEnabled -> "silent hours"
            else -> return ReplyDecision(false, "no trigger")
        }
        if (lastReplyAt > 0 && now - lastReplyAt < cooldownMs)
            return ReplyDecision(false, "cooldown")
        return ReplyDecision(true, trigger)
    }

    /** Spam keyword filter: case-insensitive substring on the body.
     *  Empty keywords ignored; a keyword alone never hides OTPs unless
     *  the user literally listed a word in the OTP text. */
    fun spamMatch(body: String, keywords: List<String>): String? {
        val b = body.lowercase()
        return keywords.map { it.trim().lowercase() }
            .firstOrNull { it.isNotEmpty() && b.contains(it) }
    }

    // ---- T9 keypad contact search ----
    private val t9 = mapOf(
        'a' to '2', 'b' to '2', 'c' to '2', 'd' to '3', 'e' to '3', 'f' to '3',
        'g' to '4', 'h' to '4', 'i' to '4', 'j' to '5', 'k' to '5', 'l' to '5',
        'm' to '6', 'n' to '6', 'o' to '6', 'p' to '7', 'q' to '7', 'r' to '7',
        's' to '7', 't' to '8', 'u' to '8', 'v' to '8', 'w' to '9', 'x' to '9',
        'y' to '9', 'z' to '9')
    fun t9Digits(name: String): String =
        name.lowercase().mapNotNull { t9[it] }.joinToString("")
    /** Match if typed digits are a prefix of any name-word's T9 form,
     *  or appear inside the phone number's digits. */
    fun t9Match(name: String, number: String, typed: String): Boolean {
        val q = digits(typed)
        if (q.length < 2) return false
        if (digits(number).contains(q)) return true
        return name.lowercase().split(Regex("[^a-z]+"))
            .any { it.isNotEmpty() && t9Digits(it).startsWith(q) }
    }

    fun initials(name: String, number: String = ""): String {
        val words = name.trim().split(Regex("\\s+")).filter { it.isNotEmpty() }
        if (words.isEmpty()) return if (digits(number).isNotEmpty()) "#" else "?"
        if (words.size == 1) return words[0].take(1).uppercase()
        return (words.first().take(1) + words.last().take(1)).uppercase()
    }

    // ---- call recording mix (16 kHz PCM16 mono frames) ----
    /** Saturating mix of downlink + uplink; shorter side zero-padded. */
    fun mixPcm(a: ByteArray, b: ByteArray): ByteArray {
        val len = maxOf(a.size, b.size) / 2 * 2
        val out = ByteArray(len)
        fun sample(buf: ByteArray, i: Int): Int {
            if (i + 1 >= buf.size) return 0
            val v = (buf[i].toInt() and 0xFF) or (buf[i + 1].toInt() shl 8)
            return if (v > 32767) v - 65536 else v
        }
        var i = 0
        while (i < len) {
            val mixed = (sample(a, i) + sample(b, i)).coerceIn(-32768, 32767)
            out[i] = (mixed and 0xFF).toByte()
            out[i + 1] = ((mixed shr 8) and 0xFF).toByte()
            i += 2
        }
        return out
    }
    /** 44-byte WAV header for 16 kHz mono PCM16. */
    fun wavHeader(dataBytes: Long, sampleRate: Int = 16000): ByteArray {
        val h = ByteArray(44)
        fun putStr(off: Int, s: String) { s.forEachIndexed { i, c -> h[off + i] = c.code.toByte() } }
        fun put32(off: Int, v: Long) { for (i in 0..3) h[off + i] = ((v shr (8 * i)) and 0xFF).toByte() }
        fun put16(off: Int, v: Int) { h[off] = (v and 0xFF).toByte(); h[off + 1] = ((v shr 8) and 0xFF).toByte() }
        putStr(0, "RIFF"); put32(4, 36 + dataBytes); putStr(8, "WAVE")
        putStr(12, "fmt "); put32(16, 16); put16(20, 1); put16(22, 1)
        put32(24, sampleRate.toLong()); put32(28, sampleRate * 2L)
        put16(32, 2); put16(34, 16); putStr(36, "data"); put32(40, dataBytes)
        return h
    }

    // ---- gateway health alerts (edge-triggered, no spam) ----
    /** Alert once when battery crosses below 20% while not charging;
     *  re-arm at >=25% or when charging. Returns (alertNow, armed). */
    fun batteryAlert(level: Int, charging: Boolean, armed: Boolean): Pair<Boolean, Boolean> = when {
        level < 0 -> false to armed
        charging || level >= 25 -> false to true
        level < 20 && armed -> true to false
        else -> false to armed
    }
    /** Signal-loss alert after 2 consecutive no-signal checks
     *  (level 0 or unknown -1 after having had signal), once until
     *  signal returns. Returns (alertNow, consecutiveBad, alerted). */
    fun signalAlert(level: Int, hadSignal: Boolean, badStreak: Int,
                    alerted: Boolean): Triple<Boolean, Int, Boolean> {
        if (level > 0) return Triple(false, 0, false)
        if (!hadSignal) return Triple(false, 0, alerted)
        val streak = badStreak + 1
        return if (streak >= 2 && !alerted) Triple(true, streak, true)
               else Triple(false, streak, alerted)
    }

    // ---- shop mode call-back queue ----
    data class ShopEntry(val id: String, val number: String, val name: String,
                         val date: Long, val count: Int, val done: Boolean)
    /** Add a missed call: same number already queued (not done) inside
     *  4h merges into one entry with count+1 and freshest date. */
    fun shopAdd(queue: List<ShopEntry>, number: String, name: String,
                date: Long): List<ShopEntry> {
        if (digits(number).length < 7) return queue
        val idx = queue.indexOfFirst {
            !it.done && sameNumber(it.number, number) && date - it.date < 4 * 3600_000L }
        if (idx >= 0) {
            val e = queue[idx]
            val merged = e.copy(date = date, count = e.count + 1,
                name = name.ifBlank { e.name })
            return listOf(merged) + queue.filterIndexed { i, _ -> i != idx }
        }
        val entry = ShopEntry("shop_${date}_${digits(number).takeLast(7)}",
            number, name, date, 1, false)
        return (listOf(entry) + queue).take(100)
    }

    // ---- scheduled SMS ----
    fun dueScheduled(at: Long, now: Long, sent: Boolean): Boolean = !sent && at <= now
}
