package dev.kore.phone.ui

import android.content.Intent
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.TextView
import androidx.recyclerview.widget.RecyclerView

fun android.app.Activity.chatCard(): LinearLayout = LinearLayout(this).apply {
    orientation = LinearLayout.HORIZONTAL
    gravity = Gravity.CENTER_VERTICAL
    setPadding(dp(14), dp(12), dp(14), dp(12))
    pressFill(Tone.l1, Tone.l2, Radius.row, Tone.hair)
    layoutParams = RecyclerView.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(8) }
    addView(android.widget.FrameLayout(context).apply {
        addView(android.widget.ImageView(context), android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        addView(Spinner(context, Tone.spinClaude).apply { visibility = View.GONE }, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
        addView(PromptMark(context).apply { visibility = View.GONE }, android.widget.FrameLayout.LayoutParams(dp(17), dp(17)))
    }, LinearLayout.LayoutParams(dp(17), dp(17)).apply { marginEnd = dp(12) })
    addView(LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        addView(LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(label("").apply { type(Type.Body); maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(android.widget.ImageView(context).apply {
                setImageResource(dev.kore.phone.R.drawable.i_pin)
                imageTintList = android.content.res.ColorStateList.valueOf(Tone.faint)
                visibility = View.GONE
            }, LinearLayout.LayoutParams(dp(12), dp(12)).apply { marginStart = dp(8) })
            addView(View(context).apply { background = shape(Tone.err, 4); visibility = View.GONE }, LinearLayout.LayoutParams(dp(8), dp(8)).apply { marginStart = dp(8) })
            addView(label("").apply { type(Type.Caption); setTextColor(Tone.faint); setPadding(dp(8), 0, 0, 0) })
        })
        addView(label("").apply { type(Type.Callout); setTextColor(Tone.dim); maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END; setPadding(0, dp(2), 0, 0) })
    }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
}

fun android.app.Activity.bindChatCard(v: LinearLayout, row: DeviceList.Row, open: (() -> Unit)? = null) {
    val lead = v.getChildAt(0) as android.widget.FrameLayout
    val logo = lead.getChildAt(0) as android.widget.ImageView
    val spinner = lead.getChildAt(1) as Spinner
    val prompt = lead.getChildAt(2) as PromptMark
    val text = v.getChildAt(1) as LinearLayout
    val top = text.getChildAt(0) as LinearLayout
    val title = top.getChildAt(0) as TextView
    val pin = top.getChildAt(1)
    val dot = top.getChildAt(2)
    val age = top.getChildAt(3) as TextView
    val line = text.getChildAt(1) as TextView
    val working = row.cue == DeviceList.Cue.WORKING
    val needs = row.cue == DeviceList.Cue.NEEDS && row.chatId != null
    if (row.chatId == null) {
        logo.setImageResource(dev.kore.phone.R.drawable.i_folder)
        logo.imageTintList = android.content.res.ColorStateList.valueOf(Tone.dim)
    } else {
        logo.setImageResource(providerLogo(row.provider))
        logo.imageTintList = logoTint(row.arsenalTier)?.let { android.content.res.ColorStateList.valueOf(it) }
    }
    logo.visibility = if (working || needs || row.prompt) View.INVISIBLE else View.VISIBLE
    spinner.visibility = if (needs || (working && !row.prompt)) View.VISIBLE else View.GONE
    spinner.needsYou = needs
    prompt.visibility = if (row.prompt && !needs) View.VISIBLE else View.GONE
    spinner.tint = workTint(row.provider, row.arsenalTier)
    prompt.tint = spinner.tint
    title.text = row.title
    val strong = row.unread || working || row.cue == DeviceList.Cue.NEEDS
    title.type(if (strong) Type.BodyMedium else Type.Body)
    title.setTextColor(Tone.text)
    age.text = row.age
    pin.visibility = if (row.pinned) View.VISIBLE else View.GONE
    dot.visibility = if (row.reminded) View.VISIBLE else View.GONE
    line.text = row.waiting?.let { android.text.SpannableStringBuilder(waitingPrefix(it)).append(row.line) } ?: row.line
    line.visibility = if (row.line.isEmpty() && row.waiting == null) View.GONE else View.VISIBLE
    line.setTextColor(when (row.cue) {
        DeviceList.Cue.NEEDS -> if (needs) Tone.dim else Tone.warn
        DeviceList.Cue.FAILED -> Tone.err
        else -> Tone.dim
    })
    v.contentDescription = listOf(row.title, if (row.pinned) "pinned" else "", if (row.reminded) "reminder" else "", row.age, if (row.unread) "unread" else "", if (row.prompt) "background commands running" else if (working) "working" else "", row.waiting?.words ?: "", row.line).filter { it.isNotEmpty() }.joinToString(", ")
    v.setOnClickListener {
        if (open != null) open()
        else if (row.chatId != null) startActivity(Intent(this, ChatActivity::class.java).putExtra("chat", row.chatId))
        else startActivity(Intent(this, WindowActivity::class.java).putExtra("window", row.windowId))
    }
}
