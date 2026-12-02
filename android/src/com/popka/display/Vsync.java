package com.popka.display;

import android.view.Choreographer;

/**
 * Сетка обновлений экрана планшета: время последнего обновления (Choreographer — метка вертикального обхода) и шаг.
 * Обновляется в главном потоке каждое обновление, пока приложение на экране; читается из любого потока.
 */
final class Vsync implements Choreographer.FrameCallback {
    static volatile long last;                   // нс, System.nanoTime
    static volatile long period = 16_666_667;    // нс, по частоте экрана
    private boolean running;

    void start(float refreshHz) {
        if (refreshHz > 1) period = Math.round(1e9 / refreshHz);
        if (running) return;
        running = true;
        Choreographer.getInstance().postFrameCallback(this);
    }

    void stop() { running = false; }

    /** Раз в обновление, в главном потоке (палец лежит — хват начинается без движения). */
    Runnable onFrame;

    @Override public void doFrame(long frameTimeNanos) {
        last = frameTimeNanos;
        if (onFrame != null) onFrame.run();
        if (running) Choreographer.getInstance().postFrameCallback(this);
    }

    /** Ближайшее к t обновление экрана (по сетке от последнего известного). */
    static long snap(long t) {
        long l = last, p = period;
        if (l == 0) return t;
        return l + Math.round((double) (t - l) / p) * p;
    }
}
