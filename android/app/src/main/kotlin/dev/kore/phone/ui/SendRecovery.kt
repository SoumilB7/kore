package dev.kore.phone.ui

object SendRecovery {
    enum class Step { Done, Reupload, Restore }

    fun step(ok: Boolean, code: String?, hasFiles: Boolean, retried: Boolean): Step = when {
        ok -> Step.Done
        code == "gone.blob" && hasFiles && !retried -> Step.Reupload
        else -> Step.Restore
    }

    fun restored(sent: String, typed: String): String = when {
        sent.isBlank() -> typed
        typed.isBlank() -> sent
        typed.startsWith(sent) -> typed
        else -> sent + "\n" + typed
    }

    fun line(code: String?, message: String?, device: String): String {
        val why = when (code) {
            "gone.blob" -> "Not sent: the files didn't reach $device."
            "expired" -> "Not sent: connection lost."
            "offline" -> "Not sent: not connected to $device."
            "upload" -> "Not sent: the files couldn't go to $device again${message?.let { " ($it)" } ?: ""}."
            else -> sendWords(code, message)
        }
        return "$why Your message is kept."
    }
}

fun sendWords(code: String?, message: String?): String = when (code) {
    "denied.sendCap" -> "This chat only takes messages on the Mac."
    "denied.raiseMode" -> message ?: "That needs your fingerprint first."
    "stale.card", "gone.card" -> "That card changed. Look again."
    "rateLimited" -> "Too fast. Try again in a moment."
    else -> deviceWords(message)?.let { "Not sent: $it" } ?: "Not sent (${code ?: "refused"})."
}

fun answerWords(code: String?, message: String?, device: String, box: Boolean): String = when (code) {
    "denied.raiseMode" -> "Allow this on $device, or update ${if (box) "kore-host" else "Kore"} there."
    else -> sendWords(code, message)
}
