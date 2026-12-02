package com.popka.display;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;

import java.io.File;
import java.io.FileOutputStream;
import java.nio.ByteBuffer;
import java.nio.file.Files;

/**
 * Обои Mac для заставки дока: Mac шлёт их опорным кадром HEVC (files/wall.hevc, как Pi); здесь — распаковать
 * аппаратно в картинку (YUV BT.709 узкого диапазона → RGB) и сохранить files/wall.jpg — заставка берёт её сразу, с
 * первого кадра приложения и без связи. Своим потоком, раз на смену обоев.
 */
final class WallImage {
    static Bitmap load(File dir) {
        File j = new File(dir, "wall.jpg");
        return j.exists() ? BitmapFactory.decodeFile(j.getPath()) : null;
    }

    static Bitmap decodeAndSave(File dir) throws Exception {
        byte[] d = Files.readAllBytes(new File(dir, "wall.hevc").toPath());
        MediaCodec c = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC);
        try {
            MediaFormat f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 2560, 1600);
            f.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
            f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, d.length + 1024);
            c.configure(f, null, null, 0);
            c.start();
            int in = c.dequeueInputBuffer(1_000_000);
            if (in < 0) throw new IllegalStateException("нет входного буфера");
            ByteBuffer b = c.getInputBuffer(in);
            b.clear(); b.put(d);
            c.queueInputBuffer(in, 0, d.length, 0, 0);
            int eos = c.dequeueInputBuffer(1_000_000);
            if (eos >= 0) c.queueInputBuffer(eos, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            long until = System.currentTimeMillis() + 3000;
            while (System.currentTimeMillis() < until) {
                int out = c.dequeueOutputBuffer(info, 100_000);
                if (out < 0) continue;
                if (info.size > 0) {
                    Image im = c.getOutputImage(out);
                    Bitmap bmp = im != null ? toBitmap(im) : null;
                    if (im != null) im.close();
                    c.releaseOutputBuffer(out, false);
                    if (bmp == null) throw new IllegalStateException("кадр не читается");
                    File t = new File(dir, "wall.jpg.new");
                    try (FileOutputStream o = new FileOutputStream(t)) { bmp.compress(Bitmap.CompressFormat.JPEG, 92, o); }
                    t.renameTo(new File(dir, "wall.jpg"));
                    return bmp;
                }
                c.releaseOutputBuffer(out, false);
                if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) break;
            }
            throw new IllegalStateException("кадра нет за 3 с");
        } finally {
            try { c.stop(); } catch (Exception ignored) { }
            c.release();
        }
    }

    /** YUV 4:2:0 (BT.709, узкий диапазон — так сжимает Mac) → ARGB. */
    private static Bitmap toBitmap(Image im) {
        int w = im.getCropRect().width(), h = im.getCropRect().height();
        int cx = im.getCropRect().left, cy = im.getCropRect().top;
        Image.Plane[] p = im.getPlanes();
        ByteBuffer yb = p[0].getBuffer(), ub = p[1].getBuffer(), vb = p[2].getBuffer();
        int ys = p[0].getRowStride(), us = p[1].getRowStride(), vs = p[2].getRowStride();
        int up = p[1].getPixelStride(), vp = p[2].getPixelStride();
        byte[] Y = new byte[yb.remaining()], U = new byte[ub.remaining()], V = new byte[vb.remaining()];
        yb.get(Y); ub.get(U); vb.get(V);
        int[] px = new int[w * h];
        for (int y = 0; y < h; y++) {
            int yr = (y + cy) * ys + cx, cr = ((y + cy) >> 1);
            for (int x = 0; x < w; x++) {
                int Yv = (Y[yr + x] & 0xff) - 16;
                int ci = (x + cx) >> 1;
                int Uv = (U[cr * us + ci * up] & 0xff) - 128, Vv = (V[cr * vs + ci * vp] & 0xff) - 128;
                int yy = 1192 * Yv;   // 1,164 × 1024
                int r = (yy + 1836 * Vv) >> 10, g = (yy - 218 * Uv - 546 * Vv) >> 10, b = (yy + 2163 * Uv) >> 10;
                r = r < 0 ? 0 : r > 255 ? 255 : r; g = g < 0 ? 0 : g > 255 ? 255 : g; b = b < 0 ? 0 : b > 255 ? 255 : b;
                px[y * w + x] = 0xff000000 | (r << 16) | (g << 8) | b;
            }
        }
        return Bitmap.createBitmap(px, w, h, Bitmap.Config.ARGB_8888);
    }
}
