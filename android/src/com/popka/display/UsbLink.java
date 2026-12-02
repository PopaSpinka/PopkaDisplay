package com.popka.display;

import android.os.ParcelFileDescriptor;
import android.os.Process;
import android.util.Log;

import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.net.SocketAddress;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.TimeUnit;

/**
 * Провод USB до Mac (этап 7.6, docs/TABLET.md «Провод USB»): режим аксессуара Android — Mac переключает планшет в него
 * сам (IOUSBHost) и шлёт по проводу те же пакеты, что по Wi-Fi, записями «u16 длина | пакет» подряд; длина 0 —
 * заполнитель. Передача, длина которой кратна 512 байтам, иначе ждала бы следующей (у USB конец передачи — короткий
 * пакет), — к ней дописывается заполнитель. Чтение — свой поток, пакеты — приёмнику; запись — свой поток: запись ждёт,
 * пока Mac прочтёт, приёмник ждать не должен.
 */
final class UsbLink {
    /** «Адрес» Mac по проводу — для приёмника: отвечать туда, откуда пришёл последний расшифрованный пакет. */
    static final SocketAddress ADDRESS = new SocketAddress() { @Override public String toString() { return "USB"; } };

    interface Sink {
        void packet(byte[] b, int off, int n, long t);   // из потока чтения; скопировать
        void closed(UsbLink l, String why);
    }

    private static final int BUF = 16384;   // столько ядро принимает за раз (f_accessory)
    private final ParcelFileDescriptor pfd;
    private final FileInputStream in;
    private final FileOutputStream out;
    private final Sink sink;
    private final ArrayBlockingQueue<byte[]> tx = new ArrayBlockingQueue<>(512);
    private volatile boolean alive = true;
    volatile long rxBytes, txBytes, txDropped;

    UsbLink(ParcelFileDescriptor pfd, Sink sink) {
        this.pfd = pfd;
        this.sink = sink;
        in = new FileInputStream(pfd.getFileDescriptor());
        out = new FileOutputStream(pfd.getFileDescriptor());
        Thread r = new Thread(this::readLoop, "usb-rx"), w = new Thread(this::writeLoop, "usb-tx");
        r.start();
        w.start();
    }

    boolean alive() { return alive; }

    /** Пакет — Mac (очередь полна — Mac не читает: выбросить, как потерю в эфире). */
    void write(byte[] b, int off, int n) {
        if (!alive) return;
        byte[] r = new byte[n + 2];
        r[0] = (byte) n; r[1] = (byte) (n >> 8);
        System.arraycopy(b, off, r, 2, n);
        if (!tx.offer(r)) txDropped++;
    }

    void close(String why) {
        if (!alive) return;
        alive = false;
        try { pfd.close(); } catch (Exception ignored) { }
        tx.offer(new byte[0]);   // разбудить запись
        sink.closed(this, why);
    }

    private void readLoop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        byte[] buf = new byte[BUF], acc = new byte[1 << 17];
        int have = 0;
        try {
            while (alive) {
                int n = in.read(buf);
                if (n < 0) { close("провод: Mac закрыл"); return; }
                long t = System.nanoTime();
                rxBytes += n;
                if (have + n > acc.length) { Log.w(VideoDecoder.TAG, "провод: поток сбился — сброс"); have = 0; }
                System.arraycopy(buf, 0, acc, have, n);
                have += n;
                int p = 0;
                while (have - p >= 2) {
                    int len = (acc[p] & 0xff) | (acc[p + 1] & 0xff) << 8;
                    if (have - p < 2 + len) break;
                    if (len > 0) sink.packet(acc, p + 2, len, t);
                    p += 2 + len;
                }
                if (p > 0) { System.arraycopy(acc, p, acc, 0, have - p); have -= p; }
            }
        } catch (Exception e) {
            close("провод: " + e.getMessage());
        }
    }

    private void writeLoop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        byte[] buf = new byte[BUF + 4];
        try {
            while (alive) {
                byte[] r = tx.poll(1, TimeUnit.SECONDS);
                if (r == null || r.length == 0) continue;
                int n = 0;
                do {   // что накопилось — одной передачей
                    System.arraycopy(r, 0, buf, n, r.length);
                    n += r.length;
                    r = tx.peek() != null && n + tx.peek().length <= BUF ? tx.poll() : null;
                } while (r != null && r.length > 0);
                if (n % 512 == 0) { buf[n] = 0; buf[n + 1] = 0; n += 2; }   // заполнитель: конец передачи — короткий пакет
                out.write(buf, 0, n);
                txBytes += n;
            }
        } catch (Exception e) {
            close("провод: " + e.getMessage());
        }
    }
}
