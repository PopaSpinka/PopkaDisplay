// Пробник сети Mac → планшет: приёмная сторона pi/probes/netprobe.c (тот же протокол), на Java — для app_process.
// На Mac — `build/probes/netprobe send АДРЕС_ПЛАНШЕТА sec=20 fps=60 …`; на планшете — `tools/tablet probe NetProbe`.
// Часы — System.nanoTime() (CLOCK_MONOTONIC), как у Pi. Кадр не собрался за 200 мс — отчёт с тем, что пришло.
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.SocketAddress;
import java.net.SocketTimeoutException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

public class NetProbe {
  static final int MAGIC = 0x504E4B50, DATA = 1, PING = 2, PONG = 3, REPORT = 4, SLOTS = 1024;
  static final int[] frame = new int[SLOTS], got = new int[SLOTS], cnt = new int[SLOTS], session = new int[SLOTS];
  static final boolean[] reported = new boolean[SLOTS];
  static final long[] first = new long[SLOTS], last = new long[SLOTS];
  static final SocketAddress[] from = new SocketAddress[SLOTS];

  public static void main(String[] a) throws Exception {
    int port = a.length > 0 ? Integer.parseInt(a[0]) : 47100;
    DatagramSocket s = new DatagramSocket(port);
    s.setReceiveBufferSize(16 << 20);
    s.setSoTimeout(5);
    System.out.println("NetProbe: жду на UDP " + port + ", буфер приёма " + s.getReceiveBufferSize());
    byte[] buf = new byte[2048], out = new byte[64];
    ByteBuffer in = ByteBuffer.wrap(buf).order(ByteOrder.LITTLE_ENDIAN), o = ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN);
    DatagramPacket p = new DatagramPacket(buf, buf.length), r = new DatagramPacket(out, out.length);
    long frames = 0, lastPrint = System.nanoTime(), lastScan = 0;
    for (;;) {
      boolean have = true;
      try { p.setLength(buf.length); s.receive(p); } catch (SocketTimeoutException e) { have = false; }
      long t = System.nanoTime();
      if (t - lastScan > 5_000_000L) {  // не на каждый пакет: 1024 ячейки — дорого, пакеты бы ждали
        lastScan = t;
        for (int i = 0; i < SLOTS; i++)
          if (cnt[i] != 0 && !reported[i] && t - first[i] > 200_000_000L) { report(s, o, r, i); }
      }
      if (t - lastPrint > 5_000_000_000L) { System.out.println("кадров " + frames); lastPrint = t; }
      if (!have || p.getLength() < 24 || in.getInt(0) != MAGIC) continue;
      int type = buf[4] & 0xff;
      if (type == PING) {
        System.arraycopy(buf, 0, out, 0, 24);
        out[4] = PONG;
        o.putLong(24, t);
        o.putLong(32, System.nanoTime());
        r.setData(out, 0, 40); r.setSocketAddress(p.getSocketAddress());
        s.send(r);
      } else if (type == DATA) {
        int idx = in.getShort(6) & 0xffff, c = in.getShort(8) & 0xffff, ses = in.getShort(10) & 0xffff, f = in.getInt(12);
        int k = Integer.remainderUnsigned(f, SLOTS);
        if (frame[k] != f || session[k] != ses || cnt[k] == 0) {
          frame[k] = f; session[k] = ses; cnt[k] = c; got[k] = 0; reported[k] = false; first[k] = t; from[k] = p.getSocketAddress();
          frames++;
        }
        got[k]++; last[k] = t;
        if (got[k] == cnt[k] && !reported[k]) report(s, o, r, k);
      }
    }
  }

  static void report(DatagramSocket s, ByteBuffer o, DatagramPacket r, int k) throws Exception {
    byte[] out = o.array();
    java.util.Arrays.fill(out, 0, 48, (byte) 0);
    o.putInt(0, MAGIC); out[4] = REPORT; o.putInt(12, frame[k]);
    o.putInt(24, got[k]); o.putInt(28, cnt[k]); o.putLong(32, first[k]); o.putLong(40, last[k]);
    r.setData(out, 0, 48); r.setSocketAddress(from[k]);
    s.send(r);
    reported[k] = true;
  }
}
