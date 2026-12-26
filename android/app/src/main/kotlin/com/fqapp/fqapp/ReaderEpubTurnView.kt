package com.fqapp.fqapp

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Shader
import android.view.MotionEvent
import android.view.View
import android.view.animation.AccelerateDecelerateInterpolator
import android.widget.FrameLayout
import kotlin.math.PI
import kotlin.math.hypot
import kotlin.math.sin

/** Keep the live WebView attached for input and visual commits, but don't
 * composite its text behind a transparent page while snapshots are on screen. */
internal class ReaderEpubFrame(context: Context) : FrameLayout(context) {
    var turn: ReaderEpubTurnView? = null
        set(value) {
            if (field === value) return
            field?.let { removeView(it); it.close() }
            field = value
            if (value != null) addView(value, LayoutParams(-1, -1))
        }

    override fun drawChild(canvas: Canvas, child: View, drawingTime: Long): Boolean {
        if (turn != null && child !== turn) return false
        return super.drawChild(canvas, child, drawingTime)
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_DOWN) turn?.finishAnimation()
        return super.dispatchTouchEvent(event)
    }
}

/** Snapshot equivalent of reader_page_curl.dart; the live WebView owns source positions. */
internal class ReaderEpubTurnView(
    context: Context,
    private var before: Bitmap?,
    private val direction: Int,
    private val style: String,
    private val background: Int,
) : View(context) {
    private var after: Bitmap? = null
    private var progress = 0f
    private var animator: ValueAnimator? = null
    private var completion: (() -> Unit)? = null
    private val brush = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)

    // A second pointer-down can arrive before the destination has a bitmap.
    // This view is visual only. Let the WebView receive the complete gesture.
    var interrupted = false
        private set

    init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }

    fun showTarget(bitmap: Bitmap, duration: Long, complete: () -> Unit) {
        after = bitmap
        completion = complete
        animator = ValueAnimator.ofFloat(0f, 1f).apply {
            this.duration = duration.coerceIn(0L, 2000L)
            interpolator = AccelerateDecelerateInterpolator()
            addUpdateListener { progress = it.animatedValue as Float; invalidate() }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    val callback = completion
                    completion = null
                    callback?.invoke()
                }
            })
            start()
        }
    }

    fun finishAnimation() {
        interrupted = true
        animator?.end()
    }

    fun close() {
        completion = null
        animator?.cancel()
        animator = null
        before = null
        after = null
    }

    private fun drawPage(canvas: Canvas, bitmap: Bitmap?, x: Float = 0f, y: Float = 0f) {
        if (bitmap == null || bitmap.isRecycled) return
        canvas.drawBitmap(bitmap, null, RectF(x, y, x + width, y + height), brush)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        drawFrame(canvas, after, progress)
    }

    internal fun drawFrame(canvas: Canvas, target: Bitmap?, progress: Float) {
        canvas.drawColor(background)
        if (target == null || progress <= .001f) { drawPage(canvas, before); return }
        if (progress >= .999f) { drawPage(canvas, target); return }
        val w = width.toFloat(); val h = height.toFloat(); val sign = if (direction >= 0) 1 else -1
        when (style) {
            "curl" -> drawCurl(canvas, target, progress, w, h)
            "cover" -> {
                val x = if (sign > 0) -w * progress else -w * (1 - progress)
                canvas.save()
                canvas.clipRect(w + x, 0f, w, h)
                drawPage(canvas, if (sign > 0) target else before)
                canvas.restore()
                drawPage(canvas, if (sign > 0) before else target, x)
            }
            "scroll" -> {
                drawPage(canvas, before, 0f, -sign * h * progress)
                drawPage(canvas, target, 0f, sign * h * (1 - progress))
            }
            else -> {
                drawPage(canvas, before, -sign * w * progress)
                drawPage(canvas, target, sign * w * (1 - progress))
            }
        }
    }

    private fun polygon(vararg coordinates: Float): Path = Path().apply {
        moveTo(coordinates[0], coordinates[1])
        var i = 2
        while (i < coordinates.size) { lineTo(coordinates[i], coordinates[i + 1]); i += 2 }
        close()
    }

    private fun drawCurl(canvas: Canvas, target: Bitmap, progress: Float, w: Float, h: Float) {
        val tilt = h * .18f * sin(PI * progress).toFloat()
        val topX = if (direction >= 0) w * (1 - progress) + tilt else w * progress
        val bottomX = if (direction >= 0) w * (1 - progress) else w * progress - tilt
        val visible = if (direction >= 0) polygon(0f, 0f, topX, 0f, bottomX, h, 0f, h)
            else polygon(topX, 0f, w, 0f, w, h, bottomX, h)
        val flap = if (direction >= 0) polygon(topX, 0f, w, 0f, w, h, bottomX, h)
            else polygon(0f, 0f, topX, 0f, bottomX, h, 0f, h)
        val dx = topX - bottomX; val dy = -h
        val length = hypot(dx, dy).coerceAtLeast(.001f)
        val nx = -dy / length; val ny = dx / length; val dot = nx * bottomX + ny * h
        val reflection = Matrix().apply { setValues(floatArrayOf(
            1 - 2 * nx * nx, -2 * nx * ny, 2 * dot * nx,
            -2 * nx * ny, 1 - 2 * ny * ny, 2 * dot * ny,
            0f, 0f, 1f,
        )) }
        // The destination, flat paper and reflected flap must be disjoint:
        // transparent pixels show the reader texture, never another line of text.
        if (Color.alpha(background) < 255) {
            val reflected = Path(flap).apply { transform(reflection) }
            visible.op(reflected, Path.Op.DIFFERENCE)
        }
        canvas.save(); canvas.clipPath(flap); drawPage(canvas, target); canvas.restore()
        canvas.save(); canvas.clipPath(visible); drawPage(canvas, before); canvas.restore()
        canvas.save(); canvas.concat(reflection); canvas.clipPath(flap)
        drawPage(canvas, before); canvas.drawColor(0x1f000000); canvas.restore()
        var normalX = -h / length; var normalY = (bottomX - topX) / length
        val sideX = if (direction >= 0) w else 0f
        if ((sideX - (topX + bottomX) / 2) * normalX < 0) { normalX = -normalX; normalY = -normalY }
        shadow(canvas, topX, bottomX, h, normalX * 30 * resources.displayMetrics.density, normalY * 30 * resources.displayMetrics.density, .32f)
        shadow(canvas, topX, bottomX, h, -normalX * 30 * resources.displayMetrics.density, -normalY * 30 * resources.displayMetrics.density, .28f)
    }

    private fun shadow(canvas: Canvas, top: Float, bottom: Float, h: Float, dx: Float, dy: Float, alpha: Float) {
        val middleX = (top + bottom) / 2
        brush.shader = LinearGradient(middleX, h / 2, middleX + dx, h / 2 + dy,
            Color.argb((255 * alpha).toInt(), 0, 0, 0), Color.TRANSPARENT, Shader.TileMode.CLAMP)
        canvas.drawPath(polygon(top, 0f, bottom, h, bottom + dx, h + dy, top + dx, dy), brush)
        brush.shader = null
    }
}
