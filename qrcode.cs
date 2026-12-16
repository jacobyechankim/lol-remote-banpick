// Minimal QR code encoder (byte mode, error correction level L, versions 1-10).
// Enough for a phone URL like http://<ip>:<port>/?key=<32 hex>. No external libraries.
// Follows ISO/IEC 18004: data bits -> Reed-Solomon blocks -> interleave -> zigzag placement -> mask.
using System;
using System.Collections.Generic;
using System.Text;

public static class QrCode {
    // Level L, versions 1..10: EC codewords per block, number of blocks
    static readonly int[] EccPerBlock = { 0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18 };
    static readonly int[] NumBlocks   = { 0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4 };

    // Returns modules[y, x] (true = dark), without the quiet zone.
    public static bool[,] Encode(string text) {
        byte[] data = Encoding.UTF8.GetBytes(text);
        int ver = 1;
        for (; ver <= 10; ver++) {
            int countBits = ver <= 9 ? 8 : 16;
            int needBits = 4 + countBits + data.Length * 8;
            if (needBits <= DataCodewords(ver) * 8) break;
        }
        if (ver > 10) throw new ArgumentException("text too long for QR version 10-L");
        int size = ver * 4 + 17;

        // ---- data bits ----
        var bits = new List<bool>();
        AppendBits(bits, 0x4, 4);
        AppendBits(bits, data.Length, ver <= 9 ? 8 : 16);
        foreach (byte b in data) AppendBits(bits, b, 8);
        int capBits = DataCodewords(ver) * 8;
        AppendBits(bits, 0, Math.Min(4, capBits - bits.Count));
        AppendBits(bits, 0, (8 - bits.Count % 8) % 8);
        for (int pad = 0xEC; bits.Count < capBits; pad ^= 0xEC ^ 0x11) AppendBits(bits, pad, 8);
        byte[] dataCw = new byte[bits.Count / 8];
        for (int i = 0; i < bits.Count; i++) if (bits[i]) dataCw[i >> 3] |= (byte)(1 << (7 - (i & 7)));

        // ---- error correction + interleave ----
        int numBlocks = NumBlocks[ver], blockEcc = EccPerBlock[ver];
        int rawCw = RawDataModules(ver) / 8;
        int numShort = numBlocks - rawCw % numBlocks;
        int shortLen = rawCw / numBlocks;
        byte[] div = RsDivisor(blockEcc);
        var blocks = new List<byte[]>();
        for (int i = 0, k = 0; i < numBlocks; i++) {
            int len = shortLen - blockEcc + (i < numShort ? 0 : 1);
            byte[] dat = new byte[len];
            Array.Copy(dataCw, k, dat, 0, len);
            k += len;
            byte[] ecc = RsRemainder(dat, div);
            byte[] block = new byte[shortLen + 1];
            Array.Copy(dat, 0, block, 0, len);
            Array.Copy(ecc, 0, block, shortLen + 1 - blockEcc, blockEcc);
            blocks.Add(block);
        }
        var all = new List<byte>();
        for (int i = 0; i < shortLen + 1; i++)
            for (int j = 0; j < numBlocks; j++)
                if (i != shortLen - blockEcc || j >= numShort) all.Add(blocks[j][i]);

        // ---- function patterns ----
        var mod = new bool[size, size];
        var fn = new bool[size, size];
        Action<int, int, bool> set = (x, y, dark) => { mod[y, x] = dark; fn[y, x] = true; };
        for (int i = 0; i < size; i++) { set(6, i, i % 2 == 0); set(i, 6, i % 2 == 0); }
        int[][] finders = { new[] { 3, 3 }, new[] { size - 4, 3 }, new[] { 3, size - 4 } };
        foreach (var f in finders)
            for (int dy = -4; dy <= 4; dy++)
                for (int dx = -4; dx <= 4; dx++) {
                    int d = Math.Max(Math.Abs(dx), Math.Abs(dy)), xx = f[0] + dx, yy = f[1] + dy;
                    if (xx >= 0 && xx < size && yy >= 0 && yy < size) set(xx, yy, d != 2 && d != 4);
                }
        int[] al = AlignPositions(ver, size);
        for (int i = 0; i < al.Length; i++)
            for (int j = 0; j < al.Length; j++) {
                if ((i == 0 && j == 0) || (i == 0 && j == al.Length - 1) || (i == al.Length - 1 && j == 0)) continue;
                for (int dy = -2; dy <= 2; dy++)
                    for (int dx = -2; dx <= 2; dx++) set(al[i] + dx, al[j] + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
            }
        DrawFormat(mod, fn, size, 0);   // reserve format area
        if (ver >= 7) {
            int rem = ver;
            for (int i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
            int vb = ver << 12 | rem;
            for (int i = 0; i < 18; i++) {
                bool bit = ((vb >> i) & 1) != 0;
                int a = size - 11 + i % 3, b = i / 3;
                set(a, b, bit); set(b, a, bit);
            }
        }

        // ---- data placement (zigzag) ----
        int bi = 0, totalBits = all.Count * 8;
        for (int right = size - 1; right >= 1; right -= 2) {
            if (right == 6) right = 5;
            for (int vert = 0; vert < size; vert++)
                for (int j = 0; j < 2; j++) {
                    int x = right - j;
                    bool upward = ((right + 1) & 2) == 0;
                    int y = upward ? size - 1 - vert : vert;
                    if (!fn[y, x] && bi < totalBits) {
                        mod[y, x] = ((all[bi >> 3] >> (7 - (bi & 7))) & 1) != 0;
                        bi++;
                    }
                }
        }

        // ---- choose mask with the lowest penalty ----
        int best = 0; long bestScore = long.MaxValue;
        for (int m = 0; m < 8; m++) {
            ApplyMask(mod, fn, size, m);
            DrawFormat(mod, fn, size, m);
            long s = Penalty(mod, size);
            if (s < bestScore) { bestScore = s; best = m; }
            ApplyMask(mod, fn, size, m);   // undo (XOR)
        }
        ApplyMask(mod, fn, size, best);
        DrawFormat(mod, fn, size, best);
        return mod;
    }

    static void AppendBits(List<bool> bits, int val, int len) {
        for (int i = len - 1; i >= 0; i--) bits.Add(((val >> i) & 1) != 0);
    }

    static int RawDataModules(int ver) {
        int r = (16 * ver + 128) * ver + 64;
        if (ver >= 2) {
            int n = ver / 7 + 2;
            r -= (25 * n - 10) * n - 55;
            if (ver >= 7) r -= 36;
        }
        return r;
    }

    static int DataCodewords(int ver) { return RawDataModules(ver) / 8 - EccPerBlock[ver] * NumBlocks[ver]; }

    static int[] AlignPositions(int ver, int size) {
        if (ver == 1) return new int[0];
        int n = ver / 7 + 2;
        int step = (ver * 4 + n * 2 + 1) / (n * 2 - 2) * 2;
        int[] r = new int[n];
        r[0] = 6;
        for (int i = n - 1, pos = size - 7; i >= 1; i--, pos -= step) r[i] = pos;
        return r;
    }

    static void DrawFormat(bool[,] mod, bool[,] fn, int size, int mask) {
        int data = 1 << 3 | mask;   // level L = 01
        int rem = data;
        for (int i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >> 9) * 0x537);
        int bits = (data << 10 | rem) ^ 0x5412;
        Action<int, int, bool> set = (x, y, dark) => { mod[y, x] = dark; fn[y, x] = true; };
        Func<int, bool> bit = i => ((bits >> i) & 1) != 0;
        for (int i = 0; i <= 5; i++) set(8, i, bit(i));
        set(8, 7, bit(6)); set(8, 8, bit(7)); set(7, 8, bit(8));
        for (int i = 9; i < 15; i++) set(14 - i, 8, bit(i));
        for (int i = 0; i < 8; i++) set(size - 1 - i, 8, bit(i));
        for (int i = 8; i < 15; i++) set(8, size - 15 + i, bit(i));
        set(8, size - 8, true);
    }

    static void ApplyMask(bool[,] mod, bool[,] fn, int size, int m) {
        for (int y = 0; y < size; y++)
            for (int x = 0; x < size; x++) {
                if (fn[y, x]) continue;
                bool inv;
                switch (m) {
                    case 0: inv = (x + y) % 2 == 0; break;
                    case 1: inv = y % 2 == 0; break;
                    case 2: inv = x % 3 == 0; break;
                    case 3: inv = (x + y) % 3 == 0; break;
                    case 4: inv = (x / 3 + y / 2) % 2 == 0; break;
                    case 5: inv = x * y % 2 + x * y % 3 == 0; break;
                    case 6: inv = (x * y % 2 + x * y % 3) % 2 == 0; break;
                    default: inv = ((x + y) % 2 + x * y % 3) % 2 == 0; break;
                }
                if (inv) mod[y, x] = !mod[y, x];
            }
    }

    // Penalty rules 1 (runs), 2 (2x2 blocks), 4 (dark balance). Rule 3 omitted: any mask is valid, this only helps readability.
    static long Penalty(bool[,] mod, int size) {
        long p = 0;
        for (int pass = 0; pass < 2; pass++)
            for (int a = 0; a < size; a++) {
                int run = 1;
                for (int b = 1; b < size; b++) {
                    bool cur = pass == 0 ? mod[a, b] : mod[b, a];
                    bool prev = pass == 0 ? mod[a, b - 1] : mod[b - 1, a];
                    if (cur == prev) { run++; if (run == 5) p += 3; else if (run > 5) p++; }
                    else run = 1;
                }
            }
        int dark = 0;
        for (int y = 0; y < size; y++)
            for (int x = 0; x < size; x++) {
                if (mod[y, x]) dark++;
                if (x < size - 1 && y < size - 1 && mod[y, x] == mod[y, x + 1] && mod[y, x] == mod[y + 1, x] && mod[y, x] == mod[y + 1, x + 1]) p += 3;
            }
        int total = size * size;
        p += (Math.Abs(dark * 20 - total * 10) + total - 1) / total * 10;
        return p;
    }

    static byte Mul(int x, int y) {
        int z = 0;
        for (int i = 7; i >= 0; i--) {
            z = (z << 1) ^ ((z >> 7) * 0x11D);
            z ^= ((y >> i) & 1) * x;
        }
        return (byte)z;
    }

    static byte[] RsDivisor(int degree) {
        byte[] r = new byte[degree];
        r[degree - 1] = 1;
        int root = 1;
        for (int i = 0; i < degree; i++) {
            for (int j = 0; j < degree; j++) {
                r[j] = Mul(r[j], root);
                if (j + 1 < degree) r[j] ^= r[j + 1];
            }
            root = Mul(root, 0x02);
        }
        return r;
    }

    static byte[] RsRemainder(byte[] data, byte[] div) {
        byte[] r = new byte[div.Length];
        foreach (byte b in data) {
            int factor = b ^ r[0];
            Array.Copy(r, 1, r, 0, r.Length - 1);
            r[r.Length - 1] = 0;
            for (int i = 0; i < r.Length; i++) r[i] ^= Mul(div[i], factor);
        }
        return r;
    }
}
