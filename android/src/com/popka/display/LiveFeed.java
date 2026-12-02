package com.popka.display;

import android.media.MediaFormat;
import android.util.Log;

import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.ByteBuffer;
import java.util.concurrent.LinkedBlockingQueue;

/**
 * Живой поток PopkaTV с Mac (docs/VIDEO.md, «PopkaTV»): Matroska, какой её пишет LiveMux на Mac, — EBML, Segment без
 * длины, Info, Tracks (одна дорожка H.264, avcC — CodecPrivate), дальше по кластеру на кадр (Timecode — мс,
 * SimpleBlock — кадр с длинами NAL по 4 байта). Читается своим потоком прямо из HTTP: каждый кадр — в очередь, как
 * только пришли его байты. Было (1.12) — MediaExtractor: системный кэш HTTP (NuCachedSource2 Samsung) отдаёт данные
 * страницами по 64 КБ — пока фильм идёт, это 40 мс, а на паузе (поток идёт ~30 КБ/с) кадры приходили пачками раз в
 * ~2 с, на 4 с позже своего мига, и плеер выбрасывал их как опоздавшие: экран оставался пустым.
 */
final class LiveFeed implements MoviePlayer.Feed {
    private static final long EBML = 0x1A45DFA3L, SEGMENT = 0x18538067L, TRACKS = 0x1654AE6BL, CLUSTER = 0x1F43B675L;

    private static final class Frame { final byte[] data; final long pts; Frame(byte[] d, long p) { data = d; pts = p; } }

    private final String url;
    private final LinkedBlockingQueue<Frame> frames = new LinkedBlockingQueue<>();
    private volatile boolean eos, closed;
    private volatile HttpURLConnection conn;
    private MediaFormat format;   // под this
    private String error;         // под this
    private Frame cur;            // поток плеера
    private Thread thread;

    LiveFeed(String url) { this.url = url; }

    void start() {
        thread = new Thread(this::run, "live-feed");
        thread.start();
    }

    /** Дорожка: формат распаковщику (размер, SPS и PPS) — ждать не дольше ms. */
    synchronized MediaFormat format(long ms) throws Exception {
        long until = System.nanoTime() + ms * 1_000_000L;
        while (format == null && error == null && !closed) {
            long left = (until - System.nanoTime()) / 1_000_000L;
            if (left <= 0) throw new Exception("поток не начался за " + ms / 1000 + " с");
            wait(left);
        }
        if (format == null) throw new Exception(error != null ? error : "поток закрыт");
        return format;
    }

    void close() {
        closed = true;
        HttpURLConnection c = conn;
        if (c != null) c.disconnect();   // чтение в своём потоке прервётся
        synchronized (this) { notifyAll(); }
    }

    // ── MoviePlayer.Feed: забирает поток плеера, не ждёт ──

    @Override public int read(ByteBuffer b) {
        if (cur == null) cur = frames.poll();
        if (cur == null) return eos ? -1 : -2;
        if (cur.data.length > b.remaining()) { Log.w(VideoDecoder.TAG, "живой поток: кадр больше буфера — пропуск"); cur = null; return -2; }
        b.put(cur.data);
        return cur.data.length;
    }
    @Override public long time() { return cur != null ? cur.pts : -1; }
    @Override public void next() { cur = null; }

    // ── чтение и разбор ──

    private void run() {
        try {
            HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
            conn = c;
            c.setConnectTimeout(3000);
            c.setReadTimeout(10_000);   // на паузе кадры — 3–4 в секунду; 10 с тишины — поток кончился
            c.setUseCaches(false);
            if (c.getResponseCode() != 200) throw new IOException("ответ " + c.getResponseCode());
            DataInputStream in = new DataInputStream(new BufferedInputStream(c.getInputStream(), 1 << 16));
            while (!closed) {
                long id = readId(in);
                long size = readSize(in);
                if (id == SEGMENT) continue;   // без длины — внутрь
                if (size < 0) throw new IOException("элемент без длины: " + Long.toHexString(id));
                if (size > 16 << 20) throw new IOException("элемент " + Long.toHexString(id) + " — " + size + " Б");
                if (id == TRACKS) tracks(bytes(in, (int) size));
                else if (id == CLUSTER) cluster(bytes(in, (int) size));
                else skip(in, size);   // EBML, Info и прочее
            }
        } catch (Exception e) {
            if (!closed && !(e instanceof EOFException)) {
                Log.w(VideoDecoder.TAG, "живой поток: " + e);
                synchronized (this) { error = "поток: " + e.getMessage(); notifyAll(); }
            }
        } finally {
            eos = true;
            HttpURLConnection c = conn;
            if (c != null) c.disconnect();
            synchronized (this) { notifyAll(); }
        }
    }

    /** Tracks: размер кадра и avcC → формат распаковщику (SPS и PPS — csd-0, csd-1, с начальными кодами). */
    private void tracks(byte[] b) throws IOException {
        int[] w = {0}, h = {0};
        byte[][] avcC = {null};
        walk(b, 0, b.length, (id, o, n) -> {
            if (id == 0xAE || id == 0xE0) return true;   // TrackEntry, Video — внутрь
            if (id == 0x63A2) avcC[0] = java.util.Arrays.copyOfRange(b, o, o + n);
            else if (id == 0xB0) w[0] = (int) uint(b, o, n);
            else if (id == 0xBA) h[0] = (int) uint(b, o, n);
            return false;
        });
        if (avcC[0] == null || avcC[0].length < 8) throw new IOException("в дорожке нет avcC");
        byte[] a = avcC[0];
        int p = 5, nSps = a[p++] & 0x1F;
        if (nSps < 1) throw new IOException("в avcC нет SPS");
        int spsLen = (a[p] & 0xFF) << 8 | (a[p + 1] & 0xFF); p += 2;
        byte[] sps = java.util.Arrays.copyOfRange(a, p, p + spsLen); p += spsLen;
        for (int i = 1; i < nSps; i++) { p += 2 + ((a[p] & 0xFF) << 8 | (a[p + 1] & 0xFF)); }
        int nPps = a[p++] & 0xFF;
        if (nPps < 1) throw new IOException("в avcC нет PPS");
        int ppsLen = (a[p] & 0xFF) << 8 | (a[p + 1] & 0xFF); p += 2;
        byte[] pps = java.util.Arrays.copyOfRange(a, p, p + ppsLen);
        MediaFormat f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w[0] > 0 ? w[0] : 1280, h[0] > 0 ? h[0] : 720);
        f.setByteBuffer("csd-0", ByteBuffer.wrap(annexB(sps)));
        f.setByteBuffer("csd-1", ByteBuffer.wrap(annexB(pps)));
        f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 4 << 20);
        synchronized (this) { if (format == null) { format = f; notifyAll(); } }
    }

    /** Кластер — кадр: Timecode (мс) и SimpleBlock (дорожка, смещение, флаги, NAL с длинами) → Annex B в очередь. */
    private void cluster(byte[] b) throws IOException {
        long[] tc = {0};
        walk(b, 0, b.length, (id, o, n) -> {
            if (id == 0xE7) tc[0] = uint(b, o, n);
            else if (id == 0xA3 && n > 4) {
                int q = o + 1;   // номер дорожки — 1 байт (0x81, одна дорожка)
                int off = (short) ((b[q] & 0xFF) << 8 | (b[q + 1] & 0xFF));
                q += 3;
                java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream(n + 64);
                while (q + 4 <= o + n) {
                    int len = (b[q] & 0xFF) << 24 | (b[q + 1] & 0xFF) << 16 | (b[q + 2] & 0xFF) << 8 | (b[q + 3] & 0xFF);
                    q += 4;
                    if (len <= 0 || q + len > o + n) break;
                    out.write(0); out.write(0); out.write(0); out.write(1);
                    out.write(b, q, len);
                    q += len;
                }
                frames.add(new Frame(out.toByteArray(), (tc[0] + off) * 1000));
            }
            return false;
        });
    }

    private interface Visit { boolean at(long id, int off, int len) throws IOException; }   // true — внутрь

    /** Элементы EBML в b[o, o+n): id, начало и длина тела. */
    private static void walk(byte[] b, int o, int n, Visit v) throws IOException {
        int p = o, end = o + n;
        while (p < end) {
            int il = vlen(b[p] & 0xFF, 4);
            long id = 0;
            for (int i = 0; i < il; i++) id = id << 8 | (b[p + i] & 0xFF);
            p += il;
            int sl = vlen(b[p] & 0xFF, 8);
            long size = (b[p] & 0xFF) & (0xFF >> sl);
            for (int i = 1; i < sl; i++) size = size << 8 | (b[p + i] & 0xFF);
            p += sl;
            if (size < 0 || p + size > end) throw new IOException("элемент " + Long.toHexString(id) + " за краем");
            if (v.at(id, p, (int) size)) walk(b, p, (int) size, v);
            p += size;
        }
    }

    private static int vlen(int first, int max) throws IOException {
        for (int i = 0; i < max; i++) if ((first & (0x80 >> i)) != 0) return i + 1;
        throw new IOException("плохое число EBML");
    }

    private static long readId(InputStream in) throws IOException {
        int f = in.read();
        if (f < 0) throw new EOFException();
        int n = vlen(f, 4);
        long id = f;
        for (int i = 1; i < n; i++) id = id << 8 | next(in);
        return id;
    }

    /** Длина элемента; -1 — неизвестна (все единицы). */
    private static long readSize(InputStream in) throws IOException {
        int f = next(in);
        int n = vlen(f, 8);
        long v = f & (0xFF >> n);
        boolean ones = v == (0xFF >> n);
        for (int i = 1; i < n; i++) { int x = next(in); v = v << 8 | x; ones &= x == 0xFF; }
        return ones ? -1 : v;
    }

    private static int next(InputStream in) throws IOException {
        int x = in.read();
        if (x < 0) throw new EOFException();
        return x;
    }

    private static byte[] bytes(DataInputStream in, int n) throws IOException { byte[] b = new byte[n]; in.readFully(b); return b; }

    private static void skip(DataInputStream in, long n) throws IOException {
        while (n > 0) { int s = in.skipBytes((int) Math.min(n, 1 << 20)); if (s <= 0) { next(in); s = 1; } n -= s; }
    }

    private static long uint(byte[] b, int o, int n) { long v = 0; for (int i = 0; i < n; i++) v = v << 8 | (b[o + i] & 0xFF); return v; }

    private static byte[] annexB(byte[] nal) {
        byte[] r = new byte[nal.length + 4];
        r[3] = 1;
        System.arraycopy(nal, 0, r, 4, nal.length);
        return r;
    }
}
