package dev.kore.phone.ui

import kotlinx.serialization.json.JsonObject

object LiveWork {
    private val WORK = setOf("tool", "thinking", "agent")

    sealed class Fold {
        data class One(val e: JsonObject) : Fold()
        data class Work(val key: String, val steps: List<JsonObject>, val open: Boolean) : Fold()
        data class Live(val e: JsonObject) : Fold()
        object Pending : Fold()
    }

    fun fold(entries: List<JsonObject>, open: Set<String>, running: Boolean): List<Fold> {
        val out = ArrayList<Fold>()
        var run = ArrayList<JsonObject>()
        fun flush(last: Boolean) {
            if (run.isEmpty()) return
            val key = run.first().str("id") ?: ""
            when {
                last && running -> {
                    val head = run.dropLast(1)
                    if (head.isNotEmpty()) {
                        out.add(Fold.Work(key, head, key in open))
                        if (key in open) head.forEach { out.add(Fold.One(it)) }
                    }
                    out.add(Fold.Live(run.last()))
                }
                run.size < 2 -> run.forEach { out.add(Fold.One(it)) }
                key in open -> { out.add(Fold.Work(key, run.toList(), true)); run.forEach { out.add(Fold.One(it)) } }
                else -> out.add(Fold.Work(key, run.toList(), false))
            }
            run = ArrayList()
        }
        for (e in entries) {
            if (e.str("kind") in WORK) run.add(e) else { flush(false); out.add(Fold.One(e)) }
        }
        val tailRun = run.isNotEmpty()
        flush(true)
        val last = entries.lastOrNull()
        if (running && !tailRun && !(last?.str("kind") in setOf("answer", "plan") && last?.bool("done") == false)) out.add(Fold.Pending)
        return out
    }

    data class Line(val what: String, val on: String?, val thought: Boolean = false)

    fun line(e: JsonObject): Line = when (e.str("kind")) {
        "thinking" -> Line(latestThought(e.str("text")) ?: "Thinking…", null, thought = true)
        "agent" -> Line("Agent", e.obj("agent")?.str("name")?.takeIf { it.isNotBlank() })
        else -> {
            val tool = e.obj("tool")
            Line(tool?.str("name")?.takeIf { it.isNotBlank() } ?: "Tool", target(tool?.str("summary") ?: tool?.str("path")))
        }
    }

    fun latestThought(text: String?): String? = text?.lineSequence()?.map { it.trim() }?.lastOrNull { it.isNotEmpty() }

    fun target(summary: String?): String? {
        val first = summary?.lineSequence()?.firstOrNull { it.isNotBlank() }?.trim() ?: return null
        val path = !first.contains(' ') && first.contains('/') && !first.endsWith("/")
        return if (path) first.substringAfterLast('/') else first
    }
}
