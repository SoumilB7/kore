package dev.kore.phone.ui

import android.view.ActionMode
import android.view.Menu
import android.view.MenuItem
import android.view.View
import android.widget.TextView

object TextPick {
    private val KINDS = setOf("user", "answer", "plan")

    const val MESSAGE = "Message…"

    const val MESSAGE_ID = 0x4b50

    const val ORDER = 9

    fun selectable(kind: String?): Boolean = kind in KINDS

    fun isTap(dx: Float, dy: Float, ms: Long, slop: Int, longPressMs: Long): Boolean =
        ms < longPressMs && dx * dx + dy * dy <= slop.toFloat() * slop
}

interface PickRow {
    val menu: ((View) -> Unit)?
}

interface PickWatch {
    fun picking(v: TextView, on: Boolean)
}

fun TextView.picks(on: Boolean = true) {
    if (isTextSelectable != on) setTextIsSelectable(on)
    if (on && customSelectionActionModeCallback !is PickToolbar) customSelectionActionModeCallback = PickToolbar(this)
}

private class PickToolbar(private val v: TextView) : ActionMode.Callback {
    private var watch: PickWatch? = null

    override fun onCreateActionMode(mode: ActionMode, m: Menu): Boolean {
        if (row() != null) m.add(Menu.NONE, TextPick.MESSAGE_ID, TextPick.ORDER, TextPick.MESSAGE)
        watch = up<PickWatch>()
        watch?.picking(v, true)
        return true
    }

    override fun onPrepareActionMode(mode: ActionMode, m: Menu) = false

    override fun onActionItemClicked(mode: ActionMode, item: MenuItem): Boolean {
        if (item.itemId != TextPick.MESSAGE_ID) return false
        val open = row() ?: return false
        mode.finish()
        open(v)
        return true
    }

    override fun onDestroyActionMode(mode: ActionMode) {
        watch?.picking(v, false)
        watch = null
    }

    private fun row(): ((View) -> Unit)? = up<PickRow>()?.menu

    private inline fun <reified T> up(): T? {
        var at = v.parent
        while (at != null) {
            if (at is T) return at
            at = at.parent
        }
        return null
    }
}
