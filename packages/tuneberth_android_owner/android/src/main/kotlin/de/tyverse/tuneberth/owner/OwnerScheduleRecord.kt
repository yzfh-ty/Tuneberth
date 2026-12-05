package de.tyverse.tuneberth.owner

internal data class OwnerScheduleTarget(
    val entryId: String,
    val intentRevision: Long,
    val queueOrdinal: Long,
    val accountId: String,
    val authorizationGeneration: Long?,
)

/** Strict, bounded schedule codec shared by disk and the runtime boundary. */
internal data class OwnerScheduleRecord(val revision: Long, val targets: List<OwnerScheduleTarget>) {
    fun canonical(): String = buildString {
        append("{\"revision\":").append(revision).append(",\"targets\":[")
        targets.forEachIndexed { index, target ->
            if (index != 0) append(',')
            append("{\"entryId\":").append(quote(target.entryId))
            append(",\"intentRevision\":").append(target.intentRevision)
            append(",\"queueOrdinal\":").append(target.queueOrdinal)
            append(",\"accountId\":").append(quote(target.accountId))
            append(",\"authorizationGeneration\":").append(target.authorizationGeneration ?: "null")
            append('}')
        }
        append("]}")
    }

    fun validateReplacement(previous: OwnerScheduleRecord?) {
        require(previous == null || revision >= previous.revision) { "Stale schedule revision" }
        require(previous == null || revision != previous.revision || this == previous) {
            "Schedule revision changed payload"
        }
    }

    companion object {
        const val MAX_BYTES = 16 * 1024 * 1024
        const val MAX_COUNTER = (1L shl 53) - 1
        const val MAX_TARGETS = 20000

        fun parse(input: String): OwnerScheduleRecord {
            require(input.length <= MAX_BYTES && input.toByteArray(Charsets.UTF_8).size <= MAX_BYTES)
            val root = ScheduleJson(input).read() as? Map<*, *> ?: error("Invalid schedule")
            require(root.keys == setOf("revision", "targets"))
            val revision = counter(root["revision"])
            val raw = root["targets"] as? List<*> ?: error("Invalid targets")
            require(raw.size <= MAX_TARGETS)
            val ids = hashSetOf<String>()
            val ordinals = hashSetOf<Long>()
            val targets = raw.map {
                val value = it as? Map<*, *> ?: error("Invalid target")
                require(value.keys == setOf("entryId", "intentRevision", "queueOrdinal", "accountId", "authorizationGeneration"))
                val target = OwnerScheduleTarget(
                    text(value["entryId"]), counter(value["intentRevision"]),
                    counter(value["queueOrdinal"]), text(value["accountId"]),
                    value["authorizationGeneration"]?.let(::counter),
                )
                require(ids.add(target.entryId) && ordinals.add(target.queueOrdinal))
                target
            }.sortedBy { it.queueOrdinal }
            return OwnerScheduleRecord(revision, targets)
        }

        private fun counter(value: Any?): Long = (value as? Long)?.also {
            require(it in 1..MAX_COUNTER)
        } ?: error("Invalid counter")

        private fun text(value: Any?): String = (value as? String)?.also {
            require(it.isNotEmpty() && it.length <= 1024 && it.none { unit -> unit.code < 32 || unit.code == 127 })
        } ?: error("Invalid identity")

        private fun quote(value: String): String = buildString {
            append('"')
            value.forEach { unit ->
                when (unit) {
                    '"', '\\' -> append('\\').append(unit)
                    else -> append(unit)
                }
            }
            append('"')
        }
    }
}

/** Only JSON objects, arrays, strings, null and exact safe decimal integers. */
private class ScheduleJson(private val input: String) {
    private var at = 0
    fun read(): Any? = value(0).also { whitespace(); require(at == input.length) }

    private fun value(depth: Int): Any? {
        require(depth <= 4)
        whitespace()
        return when (peek()) {
            '{' -> {
                at++
                val result = linkedMapOf<String, Any?>()
                whitespace()
                if (peek() != '}') while (true) {
                    val key = string()
                    require(!result.containsKey(key))
                    whitespace(); take(':')
                    result[key] = value(depth + 1)
                    whitespace()
                    if (peek() != ',') break
                    at++; whitespace()
                }
                take('}'); result
            }
            '[' -> {
                at++
                val result = arrayListOf<Any?>()
                whitespace()
                if (peek() != ']') while (true) {
                    require(result.size < OwnerScheduleRecord.MAX_TARGETS)
                    result.add(value(depth + 1))
                    whitespace()
                    if (peek() != ',') break
                    at++
                }
                take(']'); result
            }
            '"' -> string()
            'n' -> { require(input.startsWith("null", at)); at += 4; null }
            else -> {
                val start = at
                if (peek() == '0') at++ else {
                    require(peek() in '1'..'9')
                    while (peek() in '0'..'9') at++
                }
                input.substring(start, at).toLongOrNull() ?: error("Invalid integer")
            }
        }
    }

    private fun string(): String {
        take('"')
        val output = StringBuilder()
        while (at < input.length) {
            val character = input[at++]
            when {
                character == '"' -> return output.toString()
                character == '\\' -> {
                    require(at < input.length)
                    when (val escaped = input[at++]) {
                        '"', '\\', '/' -> output.append(escaped)
                        'b' -> output.append('\b')
                        'f' -> output.append('\u000c')
                        'n' -> output.append('\n')
                        'r' -> output.append('\r')
                        't' -> output.append('\t')
                        'u' -> {
                            val high = unicode()
                            require(!high.isLowSurrogate())
                            output.append(high)
                            if (high.isHighSurrogate()) {
                                take('\\'); take('u')
                                val low = unicode()
                                require(low.isLowSurrogate()); output.append(low)
                            }
                        }
                        else -> error("Invalid escape")
                    }
                }
                character.code < 32 || character.isLowSurrogate() -> error("Invalid string")
                character.isHighSurrogate() -> {
                    require(at < input.length && input[at].isLowSurrogate())
                    output.append(character).append(input[at++])
                }
                else -> output.append(character)
            }
        }
        error("Unterminated string")
    }

    private fun unicode(): Char {
        var result = 0
        repeat(4) {
            val digit = when (val unit = input.getOrNull(at++)) {
                in '0'..'9' -> unit!! - '0'
                in 'a'..'f' -> unit!! - 'a' + 10
                in 'A'..'F' -> unit!! - 'A' + 10
                else -> error("Invalid unicode")
            }
            result = result * 16 + digit
        }
        return result.toChar()
    }
    private fun whitespace() { while (peek() in listOf(' ', '\n', '\r', '\t')) at++ }
    private fun peek(): Char = input.getOrNull(at) ?: '\u0000'
    private fun take(unit: Char) { require(at < input.length && peek() == unit); at++ }
}
