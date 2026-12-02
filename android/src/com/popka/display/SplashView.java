package com.popka.display;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.animation.ValueAnimator;
import android.view.View;
import android.view.animation.PathInterpolator;

import java.util.Calendar;

/**
 * Заставка дока без трансляции — как экран Pi без Mac (docs/PI.md, «Обои и часы»): обои Mac во весь экран и часы на
 * них — вид часов прежнего проекта автора без дока (выбор пользователя): цифры Google Sans Flex 150 точек, тонкие (300),
 * скруглённые, одной ширины; на 16 точек ниже — дата капсом Google Sans 19 точек (500), разрядка 0,1, прозрачность
 * 85 %; тёплый белый #ECE9E3; мягкая тень (7 точек, чёрная 42 %, на 2 точки ниже). Точка — ширина экрана / 1600; слева
 * 44 точки, сверху 34. Шрифты — из приложения (assets/fonts, OFL; кладёт android/build.sh), нет их — системный.
 */
final class SplashView extends View {
    private final String[] day, month;   // дата капсом на языке планшета (res/values*/strings.xml)
    private final Paint time = new Paint(Paint.ANTI_ALIAS_FLAG), date = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint img = new Paint(Paint.FILTER_BITMAP_FLAG);
    private Bitmap wall;
    private final Rect tb = new Rect(), db = new Rect();
    private final Runnable minute = this::tick;
    private float face = 1f;   // часы с датой: 0 — не видно, 1 — на месте
    private ValueAnimator faceAnim;

    SplashView(Context c) {
        super(c);
        day = c.getResources().getStringArray(R.array.days);
        month = c.getResources().getStringArray(R.array.months);
        setBackgroundColor(Color.BLACK);
        time.setTypeface(font(c, "fonts/GoogleSansFlex.ttf", "'wght' 300, 'ROND' 100", "sans-serif-light"));
        time.setFontFeatureSettings("'tnum'");
        time.setColor(0xFFECE9E3);
        date.setTypeface(font(c, "fonts/GoogleSans.ttf", "'wght' 500", "sans-serif-medium"));
        date.setColor(0xD9ECE9E3);   // 85 %
        date.setLetterSpacing(0.1f);
    }

    private static Typeface font(Context c, String asset, String axes, String fallback) {
        try {
            return new Typeface.Builder(c.getAssets(), asset).setFontVariationSettings(axes).build();
        } catch (Exception e) {
            return Typeface.create(fallback, Typeface.NORMAL);
        }
    }

    void setWall(Bitmap b) { wall = b; invalidate(); }

    /** Часы с датой — не сразу, а когда картинка Mac уже ушла (через delayMs): не спеша, за 0,9 с, плавно в начале и в
     *  конце, съезжая на место сверху на 4 % высоты — как на мониторе Малинки (просьба пользователя 25.11: «сначала
     *  пропал весь интерфейс, экран потух, потом потихонечку часы с датой»; было — вместе с обоями). */
    void revealFace(long delayMs) {
        if (faceAnim != null) faceAnim.cancel();
        face = 0f;
        invalidate();
        faceAnim = ValueAnimator.ofFloat(0f, 1f).setDuration(900);
        faceAnim.setStartDelay(delayMs);
        faceAnim.setInterpolator(new PathInterpolator(0.65f, 0f, 0.35f, 1f));   // плавно в начале и в конце
        final long t0 = android.os.SystemClock.uptimeMillis();
        final long[] seen = {0};
        faceAnim.addUpdateListener(a -> {
            face = (float) a.getAnimatedValue();
            long now = android.os.SystemClock.uptimeMillis();
            if (seen[0] == 0 && face > 0.002f) seen[0] = now;   // замер: стали видны
            if (face >= 1f && seen[0] != 0) {
                android.util.Log.i(VideoDecoder.TAG, "заставка: часы с датой проявились через " + (seen[0] - t0)
                        + " мс после начала растворения, за " + (now - seen[0]) + " мс");
                seen[0] = -1;
            }
            invalidate();
        });
        faceAnim.start();
    }

    /** Заставка осталась (Mac снова ушёл, пока часы уходили): часы — обратно на место, за 0,3 с. */
    void keepFace() {
        if (faceAnim != null) faceAnim.cancel();
        if (face >= 1f) return;
        faceAnim = ValueAnimator.ofFloat(face, 1f).setDuration(300);
        faceAnim.addUpdateListener(a -> { face = (float) a.getAnimatedValue(); invalidate(); });
        faceAnim.start();
    }

    /** Картинка Mac вернулась: сначала уходят часы с датой — за 0,3 с, быстро и мягко, — потом then (заставка
     *  растворяется в картинку; просьба пользователя 25.11: «сначала исчезают часы, а потом плавненько экран»). */
    void hideFace(Runnable then) {
        if (faceAnim != null) faceAnim.cancel();
        if (face <= 0.002f) { face = 0f; invalidate(); then.run(); return; }
        faceAnim = ValueAnimator.ofFloat(face, 0f).setDuration(300);
        faceAnim.setInterpolator(new PathInterpolator(0.215f, 0.61f, 0.355f, 1f));   // OutCubic
        faceAnim.addUpdateListener(a -> { face = (float) a.getAnimatedValue(); invalidate(); });
        faceAnim.addListener(new android.animation.AnimatorListenerAdapter() {
            private boolean cancelled;
            @Override public void onAnimationCancel(android.animation.Animator a) { cancelled = true; }
            @Override public void onAnimationEnd(android.animation.Animator a) { if (!cancelled) then.run(); }
        });
        faceAnim.start();
    }

    @Override protected void onAttachedToWindow() { super.onAttachedToWindow(); tick(); }
    @Override protected void onDetachedFromWindow() { super.onDetachedFromWindow(); removeCallbacks(minute); }

    private void tick() {
        invalidate();
        removeCallbacks(minute);
        postDelayed(minute, 60_000 - System.currentTimeMillis() % 60_000 + 50);   // к началу следующей минуты
    }

    @Override protected void onDraw(Canvas c) {
        int w = getWidth(), h = getHeight();
        if (wall != null) {   // во весь экран, лишнее по краям — обрезать
            float s = Math.max((float) w / wall.getWidth(), (float) h / wall.getHeight());
            float dw = wall.getWidth() * s, dh = wall.getHeight() * s;
            c.drawBitmap(wall, null, new RectF((w - dw) / 2, (h - dh) / 2, (w + dw) / 2, (h + dh) / 2), img);
        }
        if (face <= 0.002f) return;
        float pt = w / 1600f;
        time.setTextSize(150 * pt);
        date.setTextSize(19 * pt);
        int shadow = Math.round(0x6B * face) << 24;   // 42 % — с прозрачностью часов
        time.setShadowLayer(7 * pt, 0, 2 * pt, shadow);
        date.setShadowLayer(7 * pt, 0, 2 * pt, shadow);
        time.setAlpha(Math.round(0xFF * face));
        date.setAlpha(Math.round(0xD9 * face));   // 85 %
        Calendar k = Calendar.getInstance();
        boolean h24 = android.text.format.DateFormat.is24HourFormat(getContext());   // как в настройках планшета (без AM/PM)
        int hour = k.get(Calendar.HOUR_OF_DAY);
        String hm = h24 ? String.format(java.util.Locale.ROOT, "%02d:%02d", hour, k.get(Calendar.MINUTE))
                : String.format(java.util.Locale.ROOT, "%d:%02d", (hour + 11) % 12 + 1, k.get(Calendar.MINUTE));
        String dl = getContext().getString(R.string.date_line, day[k.get(Calendar.DAY_OF_WEEK) - 1],
                k.get(Calendar.DAY_OF_MONTH), month[k.get(Calendar.MONTH)]);
        time.getTextBounds(hm, 0, hm.length(), tb);
        date.getTextBounds(dl, 0, dl.length(), db);
        float block = tb.height() + 16 * pt + db.height();
        float x = 44 * pt, y = 34 * pt - (1 - face) * 0.04f * block;   // левый верх чернил цифр; выходят — съезжают сверху
        c.drawText(hm, x - tb.left, y - tb.top, time);
        float y2 = y + tb.height() + 16 * pt;
        c.drawText(dl, x - db.left, y2 - db.top, date);
    }
}
