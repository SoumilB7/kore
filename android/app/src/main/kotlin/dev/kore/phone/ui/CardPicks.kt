package dev.kore.phone.ui

class CardPicks {
    val chosen = LinkedHashMap<String, MutableList<String>>()
    val other = HashSet<String>()

    fun pick(qid: String, label: String, multiple: Boolean) {
        val list = chosen.getOrPut(qid) { mutableListOf() }
        if (list.contains(label)) list.remove(label) else { if (!multiple) list.clear(); list.add(label) }
        if (!multiple) other.remove(qid)
    }

    fun pickOther(qid: String, multiple: Boolean) {
        other.add(qid)
        if (!multiple) chosen[qid]?.clear()
    }

    fun unpickOther(qid: String) { other.remove(qid) }

    fun on(qid: String, label: String) = chosen[qid]?.contains(label) == true

    fun answered(qid: String, typed: String?) =
        if (qid in other) !typed.isNullOrBlank() else chosen[qid]?.isNotEmpty() == true

    fun answers(typed: Map<String, String>): Map<String, List<String>> = LinkedHashMap<String, List<String>>().apply {
        chosen.forEach { (k, v) -> put(k, v.toList()) }
        typed.forEach { (k, t) -> t.trim().takeIf { k in other && it.isNotEmpty() }?.let { put(k, (get(k) ?: emptyList()) + it) } }
    }
}
