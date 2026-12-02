package com.popka.display;

import java.io.File;
import java.io.FileOutputStream;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.PublicKey;
import java.security.interfaces.ECPublicKey;
import java.security.spec.ECGenParameterSpec;
import java.security.spec.ECParameterSpec;
import java.security.spec.ECPoint;
import java.security.spec.ECPublicKeySpec;
import java.security.spec.PKCS8EncodedKeySpec;
import java.security.spec.X509EncodedKeySpec;
import java.util.ArrayList;
import java.util.Arrays;

import javax.crypto.Cipher;
import javax.crypto.KeyAgreement;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * Шифрование PopkaDisplay на планшете — системными средствами Android (Conscrypt): ECDH P-256, SHA-256, HMAC-SHA256,
 * AES-256-GCM. X25519 в Android 10 нет — у планшета ключи P-256 (протокол 3, docs/PROTOCOL.md); формулы — те же, что у
 * Pi и Mac. HKDF (RFC 5869) — две строки поверх системного HMAC: готового HKDF в Android 10 нет.
 */
final class Keys {
    static final int LEN = 65;   // открытый ключ: 04 ‖ X ‖ Y (X9.63)
    private static ECParameterSpec params;

    static KeyPair generate() {
        try {
            KeyPairGenerator g = KeyPairGenerator.getInstance("EC");
            g.initialize(new ECGenParameterSpec("secp256r1"));
            KeyPair k = g.generateKeyPair();
            if (params == null) params = ((ECPublicKey) k.getPublic()).getParams();
            return k;
        } catch (Exception e) { throw new IllegalStateException("P-256: " + e); }
    }

    /** Открытый ключ — 65 байт X9.63. */
    static byte[] pub(KeyPair k) {
        ECPoint w = ((ECPublicKey) k.getPublic()).getW();
        byte[] out = new byte[LEN];
        out[0] = 4;
        put32(w.getAffineX(), out, 1);
        put32(w.getAffineY(), out, 33);
        return out;
    }

    private static void put32(BigInteger v, byte[] out, int off) {
        byte[] b = v.toByteArray();   // со знаковым нулём впереди или короче 32
        int n = Math.min(b.length, 32);
        System.arraycopy(b, b.length - n, out, off + 32 - n, n);
    }

    /** Общий секрет (координата X, 32 байта) с чужим ключом X9.63; null — ключ не годится (не на кривой и т. п.). */
    static byte[] dh(PrivateKey mine, byte[] peer, int off) {
        try {
            if (peer[off] != 4) return null;
            if (params == null) generate();
            BigInteger x = new BigInteger(1, Arrays.copyOfRange(peer, off + 1, off + 33));
            BigInteger y = new BigInteger(1, Arrays.copyOfRange(peer, off + 33, off + 65));
            PublicKey p = KeyFactory.getInstance("EC").generatePublic(new ECPublicKeySpec(new ECPoint(x, y), params));
            KeyAgreement a = KeyAgreement.getInstance("ECDH");
            a.init(mine);
            a.doPhase(p, true);
            return a.generateSecret();
        } catch (Exception e) {
            return null;
        }
    }

    static byte[] sha256(byte[]... parts) {
        try {
            MessageDigest d = MessageDigest.getInstance("SHA-256");
            for (byte[] p : parts) d.update(p);
            return d.digest();
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    static byte[] hmac(byte[] key, byte[] msg) {
        try {
            Mac m = Mac.getInstance("HmacSHA256");
            m.init(new SecretKeySpec(key, "HmacSHA256"));
            return m.doFinal(msg);
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    /** HKDF-SHA-256 (RFC 5869): извлечь (HMAC(соль, ikm)) и растянуть (T1 = HMAC(prk, info ‖ 1), T2 = HMAC(prk, T1 ‖ info ‖ 2)…). */
    static byte[] hkdf(byte[] ikm, byte[] salt, String info, int len) {
        try {
            byte[] prk = hmac(salt, ikm);
            Mac m = Mac.getInstance("HmacSHA256");
            m.init(new SecretKeySpec(prk, "HmacSHA256"));
            byte[] out = new byte[len], t = new byte[0], inf = info.getBytes(StandardCharsets.UTF_8);
            for (int i = 1, o = 0; o < len; i++) {
                m.update(t);
                m.update(inf);
                m.update((byte) i);
                t = m.doFinal();
                int n = Math.min(t.length, len - o);
                System.arraycopy(t, 0, out, o, n);
                o += n;
            }
            return out;
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    static byte[] cat(byte[]... parts) {
        int n = 0;
        for (byte[] p : parts) n += p.length;
        byte[] out = new byte[n];
        int o = 0;
        for (byte[] p : parts) { System.arraycopy(p, 0, out, o, p.length); o += p.length; }
        return out;
    }

    static byte[] utf8(String s) { return s.getBytes(StandardCharsets.UTF_8); }

    static String hex(byte[] b, int n) {
        StringBuilder s = new StringBuilder();
        for (int i = 0; i < Math.min(n, b.length); i++) s.append(String.format("%02x", b[i]));
        return s.toString();
    }

    /** Постоянный ключ планшета — один на всю жизнь, в личной папке приложения (files/identity). */
    static KeyPair identity(File dir) {
        File f = new File(dir, "identity");
        try {
            if (f.exists()) {
                byte[] all = Files.readAllBytes(f.toPath());
                int n = ((all[0] & 0xff) << 8) | (all[1] & 0xff);
                KeyFactory kf = KeyFactory.getInstance("EC");
                PrivateKey priv = kf.generatePrivate(new PKCS8EncodedKeySpec(Arrays.copyOfRange(all, 2, 2 + n)));
                PublicKey pub = kf.generatePublic(new X509EncodedKeySpec(Arrays.copyOfRange(all, 2 + n, all.length)));
                if (params == null) params = ((ECPublicKey) pub).getParams();
                return new KeyPair(pub, priv);
            }
        } catch (Exception ignored) {
            // испорчен — новый (Mac сопрягать заново)
        }
        KeyPair k = generate();
        byte[] priv = k.getPrivate().getEncoded(), pub = k.getPublic().getEncoded();
        try (FileOutputStream o = new FileOutputStream(f)) {
            o.write(priv.length >> 8); o.write(priv.length & 0xff);
            o.write(priv);
            o.write(pub);
        } catch (Exception ignored) { }
        return k;
    }

    /** Сопряжённые Mac: files/paired — строка на Mac: ключ (hex) и имя. */
    static final class Paired {
        private final File file;
        final ArrayList<String[]> list = new ArrayList<>();

        Paired(File dir) {
            file = new File(dir, "paired");
            try {
                for (String l : new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8).split("\n")) {
                    int sp = l.indexOf(' ');
                    if (sp > 0) list.add(new String[]{l.substring(0, sp), l.substring(sp + 1)});
                }
            } catch (Exception ignored) { }
        }

        boolean has(byte[] key) {
            String h = hex(key, key.length);
            for (String[] p : list) if (p[0].equals(h)) return true;
            return false;
        }

        void add(byte[] key, String name) {
            String h = hex(key, key.length);
            list.removeIf(p -> p[0].equals(h));
            list.add(new String[]{h, name.replace('\n', ' ')});
            StringBuilder s = new StringBuilder();
            for (String[] p : list) s.append(p[0]).append(' ').append(p[1]).append('\n');
            try (FileOutputStream o = new FileOutputStream(file)) { o.write(utf8(s.toString())); } catch (Exception ignored) { }
        }
    }

    /** AES-256-GCM в одну сторону: nonce = направление (u32) ‖ номер (u64), little-endian; приём — окно 1024 от повторов. */
    static final class Aead {
        private final SecretKeySpec key;
        private final int dir;
        private final Cipher cipher;
        private final byte[] nonce = new byte[12];
        private long top;
        private final long[] window = new long[16];

        Aead(byte[] k, int off, int dir) {
            key = new SecretKeySpec(k, off, 32, "AES");
            this.dir = dir;
            try { cipher = Cipher.getInstance("AES/GCM/NoPadding"); } catch (Exception e) { throw new IllegalStateException(e); }
        }

        private GCMParameterSpec spec(long c) {
            nonce[0] = (byte) dir; nonce[1] = (byte) (dir >> 8); nonce[2] = (byte) (dir >> 16); nonce[3] = (byte) (dir >> 24);
            for (int i = 0; i < 8; i++) nonce[4 + i] = (byte) (c >> (8 * i));
            return new GCMParameterSpec(128, nonce);
        }

        /** Шифр ‖ метка (16 байт) — в out с off; вернёт длину. */
        int seal(long counter, byte[] aad, int aadLen, byte[] plain, int pOff, int pLen, byte[] out, int off) {
            try {
                cipher.init(Cipher.ENCRYPT_MODE, key, spec(counter));
                cipher.updateAAD(aad, 0, aadLen);
                return cipher.doFinal(plain, pOff, pLen, out, off);
            } catch (Exception e) { throw new IllegalStateException(e); }
        }

        /** Расшифровать в out с off; -1 — подделка, чужой ключ или повтор. */
        int open(long counter, byte[] aad, int aadLen, byte[] sealed, int sOff, int sLen, byte[] out, int off) {
            if (sLen < 16 || counter <= 0) return -1;
            if (counter <= top && (top - counter >= 1024 || (window[(int) ((counter % 1024) / 64)] & (1L << (counter % 64))) != 0)) return -1;
            int n;
            try {
                cipher.init(Cipher.DECRYPT_MODE, key, spec(counter));
                cipher.updateAAD(aad, 0, aadLen);
                n = cipher.doFinal(sealed, sOff, sLen, out, off);
            } catch (Exception e) {
                return -1;
            }
            if (counter > top) {
                if (counter - top >= 1024) Arrays.fill(window, 0);
                else for (long c = top + 1; c < counter; c++) window[(int) ((c % 1024) / 64)] &= ~(1L << (c % 64));
                top = counter;
            }
            window[(int) ((counter % 1024) / 64)] |= 1L << (counter % 64);
            return n;
        }
    }

    static boolean equal(byte[] a, int aOff, byte[] b, int n) {
        if (a.length < aOff + n || b.length < n) return false;
        int d = 0;
        for (int i = 0; i < n; i++) d |= a[aOff + i] ^ b[i];
        return d == 0;
    }
}
