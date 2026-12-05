package de.tyverse.tuneberth.owner

internal class InvalidOwnerFrame : IllegalArgumentException()

internal data class OwnerWireHeader(val bootId: String, val connectionId: String?)

/**
 * Validates the native routing envelope before forwarding any domain payload.
 * This strict, bounded JSON scanner has no Android dependency. It rejects
 * duplicate keys, trailing data, non-JSON literals and excessive nesting rather
 * than relying on Android JSONTokener's permissive extensions.
 */
internal object OwnerWireFrame {
    const val MAX_BYTES = 256 * 1024
    private const val MAX_DEPTH = 64

    fun connection(frame: String, bootId: String, connectionId: String): OwnerWireHeader =
        parse(frame).also {
            if (it.bootId != bootId || it.connectionId != connectionId) invalid()
        }

    fun event(frame: String, bootId: String, target: String?): OwnerWireHeader =
        parse(frame).also {
            if (it.bootId != bootId || it.connectionId != target) invalid()
        }

    fun parse(frame: String): OwnerWireHeader {
        if (frame.length > MAX_BYTES || frame.toByteArray(Charsets.UTF_8).size > MAX_BYTES) invalid()
        return Scanner(frame).read()
    }

    private fun invalid(): Nothing = throw InvalidOwnerFrame()

    private class Scanner(private val input: String) {
        private var position = 0

        fun read(): OwnerWireHeader {
            whitespace()
            take('{')
            whitespace()
            val keys = hashSetOf<String>()
            var version = false
            var bootId: String? = null
            var connectionId: String? = null
            var hasConnection = false
            if (peek() != '}') {
                while (true) {
                    val key = string()
                    if (!keys.add(key)) invalid()
                    whitespace()
                    take(':')
                    whitespace()
                    when (key) {
                        "v" -> {
                            if (number() != "1") invalid()
                            version = true
                        }
                        "bootId" -> bootId = identifier()
                        "connectionId" -> {
                            hasConnection = true
                            connectionId = if (peek() == 'n') {
                                literal("null")
                                null
                            } else identifier()
                        }
                        else -> value(1)
                    }
                    whitespace()
                    if (peek() != ',') break
                    position++
                    whitespace()
                }
            }
            take('}')
            whitespace()
            if (position != input.length || !version || bootId == null || !hasConnection) invalid()
            return OwnerWireHeader(bootId, connectionId)
        }

        private fun identifier(): String = string().also {
            if (it.isEmpty() || it.length > 128) invalid()
        }

        private fun value(depth: Int) {
            if (depth > MAX_DEPTH) invalid()
            whitespace()
            when (peek()) {
                '{' -> {
                    position++
                    whitespace()
                    val keys = hashSetOf<String>()
                    if (peek() != '}') {
                        while (true) {
                            if (!keys.add(string())) invalid()
                            whitespace()
                            take(':')
                            value(depth + 1)
                            whitespace()
                            if (peek() != ',') break
                            position++
                            whitespace()
                        }
                    }
                    take('}')
                }
                '[' -> {
                    position++
                    whitespace()
                    if (peek() != ']') {
                        while (true) {
                            value(depth + 1)
                            whitespace()
                            if (peek() != ',') break
                            position++
                        }
                    }
                    take(']')
                }
                '"' -> string()
                't' -> literal("true")
                'f' -> literal("false")
                'n' -> literal("null")
                else -> number()
            }
        }

        private fun string(): String {
            take('"')
            val output = StringBuilder()
            while (position < input.length) {
                val character = input[position++]
                when {
                    character == '"' -> return output.toString()
                    character == '\\' -> {
                        if (position >= input.length) invalid()
                        when (val escaped = input[position++]) {
                            '"', '\\', '/' -> output.append(escaped)
                            'b' -> output.append('\b')
                            'f' -> output.append('\u000c')
                            'n' -> output.append('\n')
                            'r' -> output.append('\r')
                            't' -> output.append('\t')
                            'u' -> {
                                val unit = unicodeUnit()
                                if (unit.isHighSurrogate()) {
                                    take('\\')
                                    take('u')
                                    val low = unicodeUnit()
                                    if (!low.isLowSurrogate()) invalid()
                                    output.append(unit).append(low)
                                } else {
                                    if (unit.isLowSurrogate()) invalid()
                                    output.append(unit)
                                }
                            }
                            else -> invalid()
                        }
                    }
                    character.code < 0x20 || character.isLowSurrogate() -> invalid()
                    character.isHighSurrogate() -> {
                        if (position >= input.length || !input[position].isLowSurrogate()) invalid()
                        output.append(character).append(input[position++])
                    }
                    else -> output.append(character)
                }
            }
            invalid()
        }

        private fun unicodeUnit(): Char {
            if (position + 4 > input.length) invalid()
            var value = 0
            repeat(4) {
                // JSON escapes allow ASCII hex, not Character.digit's wider
                // Unicode numeral/alphabet forms.
                val digit = when (val character = input[position++]) {
                    in '0'..'9' -> character - '0'
                    in 'a'..'f' -> character - 'a' + 10
                    in 'A'..'F' -> character - 'A' + 10
                    else -> invalid()
                }
                value = value * 16 + digit
            }
            return value.toChar()
        }

        private fun number(): String {
            val start = position
            if (peek() == '-') position++
            when (peek()) {
                '0' -> position++
                in '1'..'9' -> while (peek() in '0'..'9') position++
                else -> invalid()
            }
            if (peek() == '.') {
                position++
                if (peek() !in '0'..'9') invalid()
                while (peek() in '0'..'9') position++
            }
            if (peek() == 'e' || peek() == 'E') {
                position++
                if (peek() == '+' || peek() == '-') position++
                if (peek() !in '0'..'9') invalid()
                while (peek() in '0'..'9') position++
            }
            return input.substring(start, position)
        }

        private fun literal(value: String) {
            if (!input.startsWith(value, position)) invalid()
            position += value.length
        }

        private fun whitespace() {
            while (peek() == ' ' || peek() == '\t' || peek() == '\r' || peek() == '\n') position++
        }

        private fun peek(): Char = input.getOrNull(position) ?: '\u0000'

        private fun take(character: Char) {
            if (peek() != character || position >= input.length) invalid()
            position++
        }
    }
}
