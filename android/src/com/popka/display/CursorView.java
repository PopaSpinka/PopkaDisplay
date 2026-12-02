package com.popka.display;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.view.View;

import java.nio.ByteBuffer;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Курсор Mac своим слоем поверх картинки, как у Pi: в кадре его нет, место и форма приходят отдельно — мимо сжатия
 * и распаковки. Место — горячая точка в пикселях кадра; кадр на экране — во весь экран (scale — пикселей экрана в
 * пикселе кадра). Перерисовка — к ближайшему обновлению экрана (postInvalidateOnAnimation сам сводит частые в одну).
 */
final class CursorView extends View {
    private static final class Shape { final Bitmap bmp; final int hx, hy; Shape(Bitmap b, int x, int y) { bmp = b; hx = x; hy = y; } }
    private final ConcurrentHashMap<Integer, Shape> shapes = new ConcurrentHashMap<>();
    private volatile int x, y, shape;
    private volatile boolean visible;
    private volatile float scale = 1;

    CursorView(Context c) { super(c); }

    void setScale(float s) { scale = s; postInvalidateOnAnimation(); }

    boolean hasShape(int id) { return shapes.containsKey(id); }

    /** Форма от Mac: BGRA, альфа умножена — в Bitmap (в памяти R, G, B, A, альфа умножена). */
    void addShape(int id, int w, int h, int hotX, int hotY, byte[] bgra) {
        byte[] rgba = new byte[w * h * 4];
        for (int i = 0; i < rgba.length; i += 4) {
            rgba[i] = bgra[i + 2]; rgba[i + 1] = bgra[i + 1]; rgba[i + 2] = bgra[i]; rgba[i + 3] = bgra[i + 3];
        }
        Bitmap b = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        b.copyPixelsFromBuffer(ByteBuffer.wrap(rgba));
        shapes.put(id, new Shape(b, hotX, hotY));
        if (id == shape) postInvalidateOnAnimation();
    }

    void set(int x, int y, boolean visible, int shape) {
        if (x == this.x && y == this.y && visible == this.visible && shape == this.shape) return;
        this.x = x; this.y = y; this.visible = visible; this.shape = shape;
        postInvalidateOnAnimation();
    }

    @Override protected void onDraw(Canvas c) {
        if (!visible) return;
        Shape s = shapes.get(shape);
        if (s == null) return;
        c.drawBitmap(s.bmp, x * scale - s.hx, y * scale - s.hy, null);
    }
}
