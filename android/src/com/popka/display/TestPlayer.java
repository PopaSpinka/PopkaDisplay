package com.popka.display;

import android.os.Process;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.util.ArrayList;

/**
 * Проверка без Mac: поток HEVC (Annex B, venc_probe out=… или ffmpeg) из файла — в декодер ровным темпом, один раз.
 * Так виден путь кадра на самом экране планшета: `tools/tablet play файл [fps] [now|pts]`.
 */
final class TestPlayer extends Thread {
    private final File file;
    private final double fps;
    private final VideoDecoder decoder;
    private volatile boolean stop;

    TestPlayer(File file, double fps, VideoDecoder decoder) {
        super("test-player");
        this.file = file; this.fps = fps; this.decoder = decoder;
    }

    void finish() { stop = true; interrupt(); }

    @Override public void run() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        try {
            byte[] d = new byte[(int) file.length()];
            try (FileInputStream in = new FileInputStream(file)) { int o = 0; while (o < d.length) o += in.read(d, o, d.length - o); }
            ArrayList<int[]> aus = split(d);
            Log.i(VideoDecoder.TAG, "проверка: " + file.getName() + " — " + aus.size() + " кадров, " + fps + " к/с");
            long period = (long) (1e9 / fps), t0 = System.nanoTime() + 100_000_000L;
            for (int i = 0; i < aus.size() && !stop; i++) {
                long w = t0 + i * period - System.nanoTime();
                if (w > 0) Thread.sleep(w / 1_000_000, (int) (w % 1_000_000));
                int[] au = aus.get(i);
                byte[] copy = new byte[au[1]];
                System.arraycopy(d, au[0], copy, 0, au[1]);
                decoder.submit(copy, au[1], i * period / 1000, i == 0);
            }
            Log.i(VideoDecoder.TAG, "проверка: файл кончился");
        } catch (InterruptedException ignored) {
        } catch (Exception e) {
            Log.w(VideoDecoder.TAG, "проверка: " + e);
        }
    }

    /** Annex B → кадры: новый — с VPS/SPS/PPS/AUD/SEI или со среза first_slice_segment_in_pic_flag, если срез уже был. */
    static ArrayList<int[]> split(byte[] d) {
        ArrayList<Integer> starts = new ArrayList<>();
        for (int i = 0; i + 3 < d.length; i++)
            if (d[i] == 0 && d[i + 1] == 0 && (d[i + 2] == 1 || (d[i + 2] == 0 && d[i + 3] == 1))) {
                starts.add(i);
                i += d[i + 2] == 1 ? 2 : 3;
            }
        ArrayList<int[]> aus = new ArrayList<>();
        int auStart = -1; boolean hasVcl = false;
        for (int s : starts) {
            int h = s + (d[s + 2] == 1 ? 3 : 4);
            if (h + 2 >= d.length) break;
            int type = (d[h] >> 1) & 0x3f;
            boolean vcl = type < 32;
            boolean begins = (type >= 32 && type <= 35) || type == 39 || (vcl && (d[h + 2] & 0x80) != 0);
            if (begins && hasVcl) { aus.add(new int[]{auStart, s - auStart}); auStart = s; hasVcl = false; }
            if (auStart < 0) auStart = s;
            if (vcl) hasVcl = true;
        }
        if (auStart >= 0 && hasVcl) aus.add(new int[]{auStart, d.length - auStart});
        return aus;
    }
}
