// Пробник аппаратной распаковки HEVC на планшете: поток Annex B из файла (venc_probe out=… или ffmpeg) — в MediaCodec
// с ровным темпом, кадр — на поверхность (ImageReader, как на экран: без копии в память). Время — от подачи кадра
// (queueInputBuffer) до готового (dequeueOutputBuffer).
//   tools/tablet probe DecodeProbe ФАЙЛ [fps=60] [burst] [ll] [op=120] [nosurface] [n=…]
//   ll — ключи Qualcomm: малая задержка и кадры в порядке распаковки; op — KEY_OPERATING_RATE (скорость декодера);
//   burst — подавать без темпа (предел); nosurface — кадры в память (ByteBuffer), без поверхности.
import android.graphics.ImageFormat;
import android.hardware.HardwareBuffer;
import android.media.Image;
import android.media.ImageReader;
import android.media.MediaCodec;
import android.media.MediaFormat;
import android.os.Handler;
import android.os.HandlerThread;
import java.io.File;
import java.io.FileInputStream;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.concurrent.LinkedBlockingQueue;

public class DecodeProbe {
  static long PTSX = 1;
  static String MIME = "video/hevc";
  static boolean AUD;
  public static void main(String[] a) throws Exception {
    String path = a[0];
    if (java.util.Arrays.asList(a).contains("avc")) MIME = "video/avc";
    AUD = java.util.Arrays.asList(a).contains("aud");
    double fps = 60; boolean burst = false, ll = false, surface = true, async = false; int op = 0, limit = Integer.MAX_VALUE;
    for (String s : a) {
      if (s.startsWith("fps=")) fps = Double.parseDouble(s.substring(4));
      else if (s.equals("burst")) burst = true;
      else if (s.equals("ll")) ll = true;
      else if (s.startsWith("op=")) op = Integer.parseInt(s.substring(3));
      else if (s.equals("nosurface")) surface = false;
      else if (s.equals("async")) async = true;
      else if (s.startsWith("n=")) limit = Integer.parseInt(s.substring(2));
    }
    byte[] data = new byte[(int) new File(path).length()];
    try (FileInputStream f = new FileInputStream(path)) { int o = 0; while (o < data.length) o += f.read(data, o, data.length - o); }
    ArrayList<int[]> aus = split(data);
    int n = Math.min(aus.size(), limit);
    System.out.println("кадров " + aus.size() + " (" + data.length / 1024 + " КБ), беру " + n);

    MediaFormat fmt = MediaFormat.createVideoFormat(MIME, 2560, 1600);
    int rate = (int) Math.round(fps); long ptsx = 1;  // rate — KEY_FRAME_RATE декодеру; ptsx — во сколько раз растянуть метки кадров
    for (String s : a) { if (s.startsWith("rate=")) rate = Integer.parseInt(s.substring(5)); if (s.startsWith("ptsx=")) ptsx = Long.parseLong(s.substring(5)); }
    if (rate > 0) fmt.setInteger(MediaFormat.KEY_FRAME_RATE, rate);
    fmt.setInteger(MediaFormat.KEY_PRIORITY, 0);
    if (op > 0) fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, op);
    if (ll) {
      fmt.setInteger("vendor.qti-ext-dec-low-latency.enable", 1);
      fmt.setInteger("vendor.qti-ext-dec-picture-order.enable", 1);
    }
    for (String s : a) if (s.startsWith("vendor.")) fmt.setInteger(s.split("=")[0], Integer.parseInt(s.split("=")[1]));
    // MediaCodec берёт обработчик событий у потока-создателя: создаём его в потоке с живым Looper — там же и обратные вызовы
    HandlerThread ht = new HandlerThread("codec", android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY);
    ht.start();
    Handler handler = new Handler(ht.getLooper());
    final MediaCodec[] box = new MediaCodec[1];
    java.util.concurrent.CountDownLatch made = new java.util.concurrent.CountDownLatch(1);
    handler.post(() -> { try { box[0] = MediaCodec.createDecoderByType(MIME); } catch (Exception e) { e.printStackTrace(); } made.countDown(); });
    made.await();
    MediaCodec dec = box[0];
    ImageReader reader = null;
    if (surface) {
      reader = ImageReader.newInstance(2560, 1600, ImageFormat.PRIVATE, 4, HardwareBuffer.USAGE_GPU_SAMPLED_IMAGE);
    }
    PTSX = ptsx;
    final long[] tIn = new long[n], tOut = new long[n];
    final long periodNs = (long) (1e9 / fps);
    final ImageReader rd = reader;
    final int total = n;
    final int[] outs = {0}, errs = {0};
    final LinkedBlockingQueue<Integer> freeIn = new LinkedBlockingQueue<>();
    if (async) {  // как в приложении: обратные вызовы MediaCodec своим потоком
      dec.setCallback(new MediaCodec.Callback() {
        public void onInputBufferAvailable(MediaCodec c, int idx) { freeIn.add(idx); }
        public void onOutputBufferAvailable(MediaCodec c, int idx, MediaCodec.BufferInfo info) {
          long t = System.nanoTime();
          int i = (int) (info.presentationTimeUs * 1000 / periodNs / PTSX);
          if (i >= 0 && i < total) tOut[i] = t;
          outs[0]++;
          if (rd != null) { c.releaseOutputBuffer(idx, t); Image im; while ((im = rd.acquireLatestImage()) != null) im.close(); }
          else c.releaseOutputBuffer(idx, false);
        }
        public void onError(MediaCodec c, MediaCodec.CodecException e) { errs[0]++; System.out.println("ошибка: " + e); }
        public void onOutputFormatChanged(MediaCodec c, MediaFormat f) { }
      }, handler);
    }
    dec.configure(fmt, surface ? reader.getSurface() : null, null, 0);
    dec.start();
    if (java.util.Arrays.asList(a).contains("fmt")) { System.out.println("вход: " + dec.getInputFormat()); System.out.println("выход: " + dec.getOutputFormat()); }
    System.out.println("декодер " + dec.getName() + ", " + (surface ? "на поверхность" : "в память") + (ll ? ", ll" : "") +
        (op > 0 ? ", op=" + op : "") + (burst ? ", без темпа" : String.format(", темп %.0f", fps)));

    final boolean[] done = {false};
    Thread out = new Thread(() -> {
      MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
      while (outs[0] < total && !done[0]) {
        int idx = dec.dequeueOutputBuffer(info, 100_000);
        if (idx < 0) continue;
        long t = System.nanoTime();
        int i = (int) (info.presentationTimeUs * 1000 / periodNs / PTSX);
        if (i >= 0 && i < total) tOut[i] = t;
        outs[0]++;
        dec.releaseOutputBuffer(idx, rd != null);
        if (rd != null) {  // кадр на поверхности: забрать и отпустить, как экран
          Image im;
          while ((im = rd.acquireLatestImage()) != null) im.close();
        }
      }
    });
    out.setPriority(Thread.MAX_PRIORITY);
    if (!async) out.start();
    Thread.currentThread().setPriority(Thread.MAX_PRIORITY);
    long t0 = System.nanoTime() + 50_000_000L;
    for (int i = 0; i < n; i++) {
      if (!burst) { long w = t0 + i * periodNs - System.nanoTime(); if (w > 0) Thread.sleep(w / 1_000_000, (int) (w % 1_000_000)); }
      int idx;
      if (async) { Integer x = freeIn.poll(2, java.util.concurrent.TimeUnit.SECONDS); if (x == null) { System.out.println("нет входных буферов 2 с, кадр " + i); break; } idx = x; }
      else while ((idx = dec.dequeueInputBuffer(10_000)) < 0) { }
      ByteBuffer b = dec.getInputBuffer(idx);
      int[] au = aus.get(i);
      b.clear(); b.put(data, au[0], au[1]);
      tIn[i] = System.nanoTime();
      dec.queueInputBuffer(idx, 0, au[1], i * periodNs * ptsx / 1000, 0);
      if (AUD) {  // следом — один разделитель кадров (AUD): вдруг декодер ждёт начала следующего кадра, чтобы отдать этот
        int j;
        if (async) { Integer x = freeIn.poll(2, java.util.concurrent.TimeUnit.SECONDS); if (x == null) break; j = x; }
        else while ((j = dec.dequeueInputBuffer(10_000)) < 0) { }
        ByteBuffer ab = dec.getInputBuffer(j);
        byte[] aud = MIME.equals("video/avc") ? new byte[]{0, 0, 0, 1, 9, (byte) 0xf0} : new byte[]{0, 0, 0, 1, 0x46, 0x01, 0x50};
        ab.clear(); ab.put(aud);
        dec.queueInputBuffer(j, 0, aud.length, i * periodNs * ptsx / 1000 + 1, 0);
      }
    }
    long tEnd = System.currentTimeMillis() + 2000;
    while (outs[0] < n && System.currentTimeMillis() < tEnd) Thread.sleep(10);
    done[0] = true;
    if (!async) out.join();
    long span = 0; for (int i = n - 1; i >= 0; i--) if (tOut[i] != 0) { span = tOut[i] - tIn[0]; break; }
    double[] lat = new double[n]; int m = 0, lost = 0;
    for (int i = 5; i < n; i++) { if (tOut[i] == 0) { lost++; continue; } lat[m++] = (tOut[i] - tIn[i]) / 1e6; }
    Arrays.sort(lat, 0, m);
    System.out.println(String.format("распаковка: медиана %.2f / 95%% %.2f / 99%% %.2f / макс %.2f мс; вышло %d из %d (нет %d); %.1f к/с",
        lat[m / 2], lat[(int) (m * 0.95)], lat[(int) (m * 0.99)], lat[m - 1], outs[0], n, lost, n / (span / 1e9)));
    dec.stop(); dec.release();
    if (reader != null) reader.close();
    System.exit(0);
  }

  // Annex B → кадры (access units): новый — с VPS/SPS/PPS/AUD/SEI или со среза first_slice_segment_in_pic_flag,
  // если в текущем уже есть срез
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
      boolean vcl, begins;
      if (MIME.equals("video/avc")) {  // H.264: срезы 1 и 5, first_mb_in_slice = 0 — первый бит ue(v); SPS/PPS/AUD/SEI
        int type = d[h] & 0x1f;
        vcl = type == 1 || type == 5;
        begins = (type >= 6 && type <= 9) || (vcl && (d[h + 1] & 0x80) != 0);
      } else {
        int type = (d[h] >> 1) & 0x3f;
        vcl = type < 32;
        begins = (type >= 32 && type <= 35) || type == 39 || (vcl && (d[h + 2] & 0x80) != 0);
      }
      if (begins && hasVcl) { aus.add(new int[]{auStart, s - auStart}); auStart = s; hasVcl = false; }
      if (auStart < 0) auStart = s;
      if (vcl) hasVcl = true;
    }
    if (auStart >= 0 && hasVcl) aus.add(new int[]{auStart, d.length - auStart});
    return aus;
  }
}
