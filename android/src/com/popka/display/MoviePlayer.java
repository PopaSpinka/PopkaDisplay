package com.popka.display;

import android.media.MediaCodec;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.os.Process;
import android.util.Log;
import android.view.Surface;

import java.nio.ByteBuffer;

/**
 * Видео на экран (docs/VIDEO.md): планшет сам качает файл по адресу от Mac (MediaExtractor: HTTP, MP4, WebM, MKV, TS;
 * живой поток PopkaTV — свой разбор, LiveFeed)
 * и распаковывает его видеочипом (MediaCodec: H.264, HEVC, VP9; AV1 у Snapdragon 670 нет) прямо на поверхность экрана,
 * а каждый кадр отдаёт с меткой «показать в этот миг» (releaseOutputBuffer со временем System.nanoTime): миг — по линии
 * времени Mac, уже в часах планшета («в момент at слышен кадр media, скорость rate»). Звук остаётся на Mac. Свой поток.
 */
final class MoviePlayer {
    static final int OPENING = 1, READY = 2, SHOWN = 3, BUFFERING = 4, PLAYING = 5, ERROR = 6, ENDED = 7, STOPPED = 8;
    private static final long MS = 1_000_000L;

    /** Откуда кадры: файл или куски YouTube по адресу (MediaExtractor) — или живой поток PopkaTV (LiveFeed). */
    interface Feed {
        int read(ByteBuffer b);   // кадр — в буфер: размер; -1 — конец; -2 — следующего ещё нет (живой поток)
        long time();              // метка этого кадра, мкс
        void next();
    }

    private static final class ExtractorFeed implements Feed {
        final MediaExtractor ex;
        ExtractorFeed(MediaExtractor ex) { this.ex = ex; }
        @Override public int read(ByteBuffer b) { return ex.readSampleData(b, 0); }
        @Override public long time() { return ex.getSampleTime(); }
        @Override public void next() { ex.advance(); }
    }

    interface Listener {
        void state(int sid, int state, long mediaUs, String text);
        void size(int sid, int w, int h);   // размер кадра известен — экрану вписать картинку
    }

    final int sid;
    private final String url;
    private final boolean stream;   // раздача кусков YouTube с Mac (/mse/): уже с нужного места, без перемотки
    private final boolean live;     // живой поток PopkaTV (live=1): кадры WebRTC — без B-кадров, по порядку
    private final Surface surface;
    private final Listener listener;
    private long tlMedia, tlAt;   // под this
    private int tlRate;
    private boolean seek, still = true;
    private volatile boolean stop;
    private Thread thread;
    private int late, shown, inN, outN;
    /** Первые 5 кадров на входе и выходе распаковщика — в журнал, со временем от начала (где застревает поток). */
    private void trace(String what, long pts, int bytes) {
        if ((what.equals("вход") ? inN : outN) > 5) return;
        long[] tl = tl();
        Log.i(VideoDecoder.TAG, String.format("видео %08x: %s №%d, %.3f с (линия — %.3f с), %d Б, %.0f мс от начала", sid, what,
                what.equals("вход") ? inN : outN, pts / 1e6, mediaAt(tl[0], (int) tl[1], tl[2], System.nanoTime()) / 1e6, bytes,
                (System.nanoTime() - started) / 1e6));
    }
    private long started;

    MoviePlayer(int sid, String url, Surface surface, long mediaUs, int rate, long at, Listener l) {
        this.sid = sid;
        this.url = url;
        this.stream = url.contains("/mse/");
        this.live = url.contains("live=1");
        this.surface = surface;
        this.listener = l;
        tlMedia = mediaUs; tlRate = rate; tlAt = at;
    }

    void start() {
        thread = new Thread(this::run, "movie");
        thread.start();
    }

    /** Новая линия времени; прыжок больше 0,4 с — перемотка (и на паузе — показать кадр нового места). */
    synchronized void timeline(long mediaUs, int rate, long at) {
        long now = System.nanoTime();
        long was = mediaAt(tlMedia, tlRate, tlAt, now), will = mediaAt(mediaUs, rate, at, now);
        if (Math.abs(will - was) > 400_000) { seek = true; still = true; }
        tlMedia = mediaUs; tlRate = rate; tlAt = at;
        notifyAll();
    }

    void stop() {
        stop = true;
        synchronized (this) { notifyAll(); }
        Thread t = thread;
        if (t != null) try { t.join(2000); } catch (InterruptedException ignored) { }
    }

    private static long mediaAt(long media, int rate, long at, long t) {
        return rate <= 0 ? media : media + (t - at) / 1000 * rate / 1000;
    }

    private synchronized long[] tl() { return new long[]{tlMedia, tlRate, tlAt}; }

    private void run() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY);
        listener.state(sid, OPENING, 0, "");
        MediaExtractor ex = live ? null : new MediaExtractor();
        LiveFeed lf = live ? new LiveFeed(url) : null;
        MediaCodec codec = null;
        long t0 = System.nanoTime();
        started = t0;
        try {
            MediaFormat fmt = null;
            String mime = null;
            if (live) {   // живой поток PopkaTV — своё чтение, кадр за кадром (LiveFeed)
                lf.start();
                fmt = lf.format(8000);
                mime = MediaFormat.MIMETYPE_VIDEO_AVC;
            } else {
                ex.setDataSource(url);
                for (int i = 0; i < ex.getTrackCount(); i++) {
                    MediaFormat f = ex.getTrackFormat(i);
                    String m = f.getString(MediaFormat.KEY_MIME);
                    if (m != null && m.startsWith("video/")) { ex.selectTrack(i); fmt = f; mime = m; break; }
                }
            }
            if (fmt == null) throw new Exception("в файле нет видео");
            // размера в заголовке может не быть (было: IllegalArgumentException) — тогда узнается из распаковщика
            int w = fmt.containsKey(MediaFormat.KEY_WIDTH) ? fmt.getInteger(MediaFormat.KEY_WIDTH) : 0;
            int h = fmt.containsKey(MediaFormat.KEY_HEIGHT) ? fmt.getInteger(MediaFormat.KEY_HEIGHT) : 0;
            if (w > 0 && h > 0) listener.size(sid, w, h);
            codec = MediaCodec.createDecoderByType(mime);
            // Живой поток: кадр — на выход сразу, как распакован (без этого видеочип Qualcomm держит кадры, пока не
            // придут следующие, — на паузе, при 3–4 кадрах в секунду, это заметно). Те же ключи, что у стола
            // (VideoDecoder): в потоке WebRTC нет B-кадров, порядок распаковки — порядок показа.
            if (live && VideoDecoder.QTI && codec.getName().startsWith("OMX.qcom")) {
                fmt.setInteger("vendor.qti-ext-dec-picture-order.enable", 1);
                fmt.setInteger("vendor.qti-ext-dec-low-latency.enable", 1);
            }
            codec.configure(fmt, surface, null, 0);
            codec.setVideoScalingMode(MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT);
            codec.start();
            Log.i(VideoDecoder.TAG, String.format("видео %08x: %s %d×%d, %s%s, открыто за %.0f мс", sid, mime, w, h, codec.getName(),
                    live && VideoDecoder.QTI ? " (кадр — сразу)" : "", (System.nanoTime() - t0) / 1e6));
            loop(live ? lf : new ExtractorFeed(ex), codec);
        } catch (Exception e) {
            if (!stop) {
                Log.w(VideoDecoder.TAG, "видео " + Integer.toHexString(sid) + ": " + e, e);
                // Mac — и где упало: у IllegalStateException распаковщика текста нет (было 1.12: «java.lang.IllegalStateException»
                // посреди фильма — и не понять, на каком вызове)
                listener.state(sid, ERROR, 0, (e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName()) + where(e));
            }
        } finally {
            if (codec != null) { try { codec.stop(); } catch (Exception ignored) { } codec.release(); }
            if (ex != null) ex.release();
            if (lf != null) lf.close();
            Log.i(VideoDecoder.TAG, String.format("видео %08x: кончено — показано %d, опоздало %d", sid, shown, late));
        }
    }

    private void loop(Feed feed, MediaCodec codec) throws InterruptedException {
        MediaExtractor ex = feed instanceof ExtractorFeed ? ((ExtractorFeed) feed).ex : null;
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        boolean inEos = false, ended = false, needReady = true, buffering = false, shownOnce = false;
        long skipBelow = Long.MIN_VALUE, lastPts = Long.MIN_VALUE, lastOut = System.nanoTime(), lastShown = 0;
        int heldIn = -1;   // живой поток: буфер распаковщика взят, а кадра ещё нет — ждёт его
        long[] tl = tl();
        long want = mediaAt(tl[0], (int) tl[1], tl[2], System.nanoTime());
        // перемотать, только если файл начинается далеко от нужного места: раздача кусков YouTube с Mac уже начинается
        // рядом (с опорного кадра) — там перемотка не нужна и не умеет (поток)
        long first = feed.time();
        if (ex != null && !stream && want > 500_000 && (first < 0 || first > want + 500_000 || first < want - 15_000_000)) ex.seekTo(want, MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
        if (want > 500_000) skipBelow = want - 20_000;
        while (!stop) {
            boolean doSeek;
            synchronized (this) { doSeek = seek; seek = false; }
            if (doSeek && stream) {   // поток YouTube перемотать нельзя (было: перемотка — секунды без кадров): кадры до
                tl = tl();          // нужного места пропускаются сами, большой прыжок — Mac откроет видео заново
                skipBelow = mediaAt(tl[0], (int) tl[1], tl[2], System.nanoTime()) - 20_000;
                needReady = true;
                continue;
            }
            if (doSeek && ex != null) {
                tl = tl();
                want = mediaAt(tl[0], (int) tl[1], tl[2], System.nanoTime());
                ex.seekTo(want, MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
                codec.flush();
                heldIn = -1;
                inEos = ended = buffering = false;
                needReady = true;
                skipBelow = want - 20_000;
                Log.i(VideoDecoder.TAG, String.format("видео %08x: перемотка на %.3f с", sid, want / 1e6));
                continue;
            }
            if (ended) { synchronized (this) { if (!seek && !stop) wait(50); } continue; }
            if (!inEos) {
                int ii = heldIn >= 0 ? heldIn : codec.dequeueInputBuffer(2000);
                heldIn = -1;
                if (ii >= 0) {
                    ByteBuffer b = codec.getInputBuffer(ii);
                    int n = b == null ? -1 : feed.read(b);
                    if (n == -2) heldIn = ii;
                    else if (n < 0) { codec.queueInputBuffer(ii, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM); inEos = true; }
                    else { inN++; trace("вход", feed.time(), n); codec.queueInputBuffer(ii, 0, n, feed.time(), 0); feed.next(); }
                }
            }
            int oi = codec.dequeueOutputBuffer(info, 2000);
            if (oi < 0) {
                tl = tl();
                long now = System.nanoTime();
                if (tl[1] > 0 && !needReady && !buffering && lastPts != Long.MIN_VALUE
                        && mediaAt(tl[0], (int) tl[1], tl[2], now) - lastPts > 200_000 && now - lastOut > 200 * MS) {
                    buffering = true;
                    listener.state(sid, BUFFERING, lastPts, "");
                }
                continue;
            }
            lastOut = System.nanoTime();
            outN++; trace("выход", info.presentationTimeUs, info.size);
            if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                codec.releaseOutputBuffer(oi, false);
                ended = true;
                listener.state(sid, ENDED, Math.max(0, lastPts), "");
                continue;
            }
            long pts = info.presentationTimeUs;
            lastPts = pts;
            if (pts < skipBelow) { codec.releaseOutputBuffer(oi, false); continue; }   // перемотка: до нужного места — не показывать
            if (needReady) { needReady = false; listener.state(sid, READY, pts, ""); }
            if (buffering) { buffering = false; listener.state(sid, PLAYING, pts, ""); }
            // ждать своего мига: отдать экрану за 40 мс до него, с меткой — экран покажет в нужное обновление
            for (;;) {
                boolean s;
                synchronized (this) { s = seek; }
                if (stop || s) { codec.releaseOutputBuffer(oi, false); break; }
                tl = tl();
                long now = System.nanoTime();
                if (tl[1] <= 0) {   // пауза: один кадр на месте, дальше — держать
                    boolean st;
                    synchronized (this) { st = still; if (st) still = false; }
                    if (st) { codec.releaseOutputBuffer(oi, now); shown++; shownOnce = firstShown(shownOnce, pts); break; }
                    synchronized (this) { if (!seek && !stop && tlRate <= 0) wait(20); }
                    continue;
                }
                long target = tl[2] + (pts - tl[0]) * 1000 * 1000 / tl[1];
                if (target < now - 20 * MS) {
                    late++;
                    // опоздал — выбросить; но экран не оставлять пустым: ещё ничего не показано или ничего полсекунды —
                    // показать хоть его (было 1.12: кадры паузы приходили позже своего мига — и не показывался ни один)
                    if (shownOnce && now - lastShown < 500 * MS) { codec.releaseOutputBuffer(oi, false); break; }
                    codec.releaseOutputBuffer(oi, now);
                    shown++; lastShown = now;
                    shownOnce = firstShown(shownOnce, pts);
                    break;
                }
                if (target - now > 40 * MS) { synchronized (this) { if (!seek && !stop) wait(Math.max(1, Math.min(10, (target - now - 40 * MS) / MS))); } continue; }
                codec.releaseOutputBuffer(oi, target);
                synchronized (this) { still = false; }
                shown++; lastShown = now;
                shownOnce = firstShown(shownOnce, pts);
                break;
            }
        }
    }

    /** « — MediaCodec.dequeueOutputBuffer ← MoviePlayer.loop:170»: верхний вызов и свой, с номером строки. */
    private static String where(Exception e) {
        StackTraceElement[] st = e.getStackTrace();
        if (st.length == 0) return "";
        String r = " — " + short_(st[0]);
        for (StackTraceElement x : st) if (x.getClassName().startsWith("com.popka.")) { if (x != st[0]) r += " ← " + short_(x) + ":" + x.getLineNumber(); break; }
        return r;
    }
    private static String short_(StackTraceElement x) { String c = x.getClassName(); return c.substring(c.lastIndexOf('.') + 1) + "." + x.getMethodName(); }

    private boolean firstShown(boolean already, long pts) {
        if (!already) {
            listener.state(sid, SHOWN, pts, "");
            Log.i(VideoDecoder.TAG, String.format("видео %08x: первый кадр показан через %.0f мс от начала", sid, (System.nanoTime() - started) / 1e6));
        }
        return true;
    }
}
