using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Ports;
using System.Management;
using System.Media;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

// XIAO AUDIO LAB host. C# 5 only (Windows PowerShell Add-Type / .NET Framework).
// Levels are dBFS per AES17: a full-scale sine = 0 dBFS (RMS + 3.01 dB).

// ============================================================================
//  Signals (PC side generators + synthetic test signals), values in -1..1
// ============================================================================
public static class XSignal {
  public static double[] Tone(int rate, double freq, double dbPeak, double secs) {
    int n = (int)(rate * secs); var x = new double[n]; double a = Math.Pow(10, dbPeak / 20);
    for (int i = 0; i < n; i++) x[i] = a * Math.Sin(2 * Math.PI * freq * i / rate);
    return x;
  }
  public static double[] Noise(int rate, double dbfs, double secs, int seed) {
    int n = (int)(rate * secs); var x = new double[n]; var r = new Random(seed);
    double s = Math.Pow(10, dbfs / 20) / Math.Sqrt(2);
    for (int i = 0; i < n; i++) {
      double u1 = 1.0 - r.NextDouble(), u2 = r.NextDouble();
      x[i] = s * Math.Sqrt(-2 * Math.Log(u1)) * Math.Cos(2 * Math.PI * u2);
    }
    return x;
  }
  public static double[] Sweep(int rate, double f0, double f1, double secs, double dbPeak) {
    int n = (int)(rate * secs); var x = new double[n]; double a = Math.Pow(10, dbPeak / 20);
    double k = Math.Log(f1 / f0), fade = rate * 0.01;
    for (int i = 0; i < n; i++) {
      double t = (double)i / rate;
      double ph = 2 * Math.PI * f0 * secs / k * (Math.Exp(t / secs * k) - 1);
      double g = Math.Min(1.0, Math.Min(i / fade, (n - 1 - i) / fade));
      x[i] = a * g * Math.Sin(ph);
    }
    return x;
  }
  public static double[] Clicks(int rate, double secs) {
    int n = (int)(rate * secs); var x = new double[n]; int w = Math.Max(4, rate / 1000);
    for (int s = 0; s * rate < n; s++) for (int i = 0; i < w && s * rate + i < n; i++) x[s * rate + i] = 0.5;
    return x;
  }
  public static double[] Mix(double[] a, double[] b) {
    int n = Math.Min(a.Length, b.Length); var x = new double[n];
    for (int i = 0; i < n; i++) x[i] = a[i] + b[i];
    return x;
  }
  public static double[] AddDc(double[] a, double dc) {
    var x = new double[a.Length]; for (int i = 0; i < a.Length; i++) x[i] = a[i] + dc; return x;
  }
  public static double[] OnePoleLowpass(double[] a, int rate, double fc) {
    var x = new double[a.Length]; double k = 1 - Math.Exp(-2 * Math.PI * fc / rate), y = 0;
    for (int i = 0; i < a.Length; i++) { y += k * (a[i] - y); x[i] = y; }
    return x;
  }
  public static short[] ToPcm(double[] a) {
    var x = new short[a.Length];
    for (int i = 0; i < a.Length; i++) {
      double v = Math.Round(a[i] * 32768);
      x[i] = (short)(v > 32767 ? 32767 : v < -32768 ? -32768 : v);
    }
    return x;
  }
  // the PC test signals played on the speaker. null = nothing to play (none, silence, speech)
  public static double[] ByName(string name, int rate, double secs) {
    switch (name) {
      case "tone1k": return Tone(rate, 1000, -12, secs);
      case "sweep": return Sweep(rate, 100, 8000, Math.Min(secs, 5), -12);
      case "clicks": return Clicks(rate, secs);
      default: return null;
    }
  }
}

// ============================================================================
//  WAV (PCM16 mono)
// ============================================================================
public class XWavData { public int Rate; public short[] Samples; }
public static class XWav {
  public static byte[] Bytes(short[] x, int rate) {
    var ms = new MemoryStream(); var w = new BinaryWriter(ms);
    w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write(36 + x.Length * 2); w.Write(Encoding.ASCII.GetBytes("WAVEfmt "));
    w.Write(16); w.Write((short)1); w.Write((short)1); w.Write(rate); w.Write(rate * 2); w.Write((short)2); w.Write((short)16);
    w.Write(Encoding.ASCII.GetBytes("data")); w.Write(x.Length * 2);
    foreach (short s in x) w.Write(s);
    w.Flush(); return ms.ToArray();
  }
  public static void Write(string path, short[] x, int rate) { File.WriteAllBytes(path, Bytes(x, rate)); }
  public static XWavData Read(string path) {
    byte[] b = File.ReadAllBytes(path); var d = new XWavData(); int i = 12;
    while (i + 8 <= b.Length) {
      string id = Encoding.ASCII.GetString(b, i, 4); int len = BitConverter.ToInt32(b, i + 4);
      if (id == "fmt ") d.Rate = BitConverter.ToInt32(b, i + 12);
      if (id == "data") {
        len = Math.Min(len, b.Length - i - 8); d.Samples = new short[len / 2];
        Buffer.BlockCopy(b, i + 8, d.Samples, 0, d.Samples.Length * 2); return d;
      }
      i += 8 + len + (len & 1);
    }
    d.Samples = new short[0]; return d;
  }
}

// ============================================================================
//  Codecs: must match src/fw.ino. ids 0 pcm16, 1 pcm8, 2 ulaw, 3 ima-adpcm
//  ADPCM block (one per XAUD frame) = header (first sample i16 LE, step index u8, 0) + nibbles for
//  samples 1..n-1, low nibble first; XAUD flags bit0 = the last high nibble is padding (as fw.ino).
// ============================================================================
public class XAdpcmState { public int Pred; public int Index; }
public static class XCodec {
  public static readonly string[] Names = { "pcm16", "pcm8", "ulaw", "adpcm" };
  public static int Id(string name) { int i = Array.IndexOf(Names, name); return i < 0 ? 0 : i; }
  static readonly int[] Steps = {
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
    130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060,
    1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484,
    7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767 };
  static readonly int[] IdxAdj = { -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8 };

  public static byte UlawEnc(int s) {
    int sign = 0; if (s < 0) { sign = 0x80; s = -s; }
    if (s > 32635) s = 32635; s += 0x84;
    int exp = 7; for (int mask = 0x4000; (s & mask) == 0 && exp > 0; exp--, mask >>= 1) { }
    int mant = (s >> (exp + 3)) & 0x0F;
    return (byte)(~(sign | (exp << 4) | mant) & 0xFF);
  }
  public static short UlawDec(int u) {
    u = ~u & 0xFF; int sign = u & 0x80, exp = (u >> 4) & 7, mant = u & 0x0F;
    int s = (((mant << 3) + 0x84) << exp) - 0x84;
    return (short)(sign != 0 ? -s : s);
  }
  static int AdpcmStep(int nib, XAdpcmState st) {
    int step = Steps[st.Index], diff = step >> 3;
    if ((nib & 4) != 0) diff += step; if ((nib & 2) != 0) diff += step >> 1; if ((nib & 1) != 0) diff += step >> 2;
    st.Pred += (nib & 8) != 0 ? -diff : diff;
    if (st.Pred > 32767) st.Pred = 32767; if (st.Pred < -32768) st.Pred = -32768;
    st.Index += IdxAdj[nib]; if (st.Index < 0) st.Index = 0; if (st.Index > 88) st.Index = 88;
    return st.Pred;
  }
  public static byte[] AdpcmEncodeBlock(short[] x, int off, int n, XAdpcmState st) {
    if (n <= 0) return new byte[0];
    var b = new byte[4 + n / 2];
    st.Pred = x[off];
    b[0] = (byte)(st.Pred & 0xFF); b[1] = (byte)((st.Pred >> 8) & 0xFF); b[2] = (byte)st.Index; b[3] = 0;
    for (int i = 1; i < n; i++) {
      int diff = x[off + i] - st.Pred, nib = 0, step = Steps[st.Index];
      if (diff < 0) { nib = 8; diff = -diff; }
      if (diff >= step) { nib |= 4; diff -= step; } step >>= 1;
      if (diff >= step) { nib |= 2; diff -= step; } step >>= 1;
      if (diff >= step) nib |= 1;
      AdpcmStep(nib, st);
      int k = i - 1;
      if ((k & 1) == 0) b[4 + k / 2] = (byte)nib; else b[4 + k / 2] |= (byte)(nib << 4);
    }
    return b;
  }
  public static int AdpcmFlags(int n) { return (n > 0 && (n - 1) % 2 == 1) ? 1 : 0; }
  public static byte[] Encode(int codec, short[] x) {
    if (codec == 1) { var b = new byte[x.Length]; for (int i = 0; i < x.Length; i++) b[i] = (byte)(sbyte)(x[i] >> 8); return b; }
    if (codec == 2) { var b = new byte[x.Length]; for (int i = 0; i < x.Length; i++) b[i] = UlawEnc(x[i]); return b; }
    if (codec == 3) return AdpcmEncodeBlock(x, 0, x.Length, new XAdpcmState());  // caller passes flags = AdpcmFlags(n)
    var o = new byte[x.Length * 2]; Buffer.BlockCopy(x, 0, o, 0, o.Length); return o;
  }
  public static short[] Decode(int codec, byte[] b) { return Decode(codec, b, 0, b.Length, -1); }
  public static short[] Decode(int codec, byte[] b, int flags) { return Decode(codec, b, 0, b.Length, flags); }
  // flags < 0: unknown (ADPCM decodes every nibble)
  public static short[] Decode(int codec, byte[] b, int off, int n, int flags) {
    if (codec == 1) { var x = new short[n]; for (int i = 0; i < n; i++) x[i] = (short)(((sbyte)b[off + i]) << 8); return x; }
    if (codec == 2) { var x = new short[n]; for (int i = 0; i < n; i++) x[i] = UlawDec(b[off + i]); return x; }
    if (codec == 3) {
      if (n < 4) return new short[0];
      var st = new XAdpcmState(); st.Pred = (short)(b[off] | (b[off + 1] << 8)); st.Index = Math.Min(88, (int)b[off + 2]);
      int cnt = 1 + (n - 4) * 2 - ((flags > 0 && (flags & 1) != 0) ? 1 : 0);
      var x = new short[cnt]; x[0] = (short)st.Pred;
      for (int i = 1; i < cnt; i++) { int k = i - 1, by = b[off + 4 + k / 2]; x[i] = (short)AdpcmStep((k & 1) == 0 ? by & 15 : by >> 4, st); }
      return x;
    }
    var p = new short[n / 2]; Buffer.BlockCopy(b, off, p, 0, p.Length * 2); return p;
  }
}

// ============================================================================
//  XAUD packet: header 16 bytes LE u32 seq, u32 txMs, u16 rate, u8 codec, u8 flags, i8 rssi, u8 lqi, u16 nBytes
// ============================================================================
public class XAudioFrame { public uint Seq, TxMs; public int Rate, Codec, Flags, Rssi, NBytes; public short[] Pcm; public double PcMs; }
public static class XPacket {
  public static byte[] BuildAudio(uint seq, uint txMs, int rate, int codec, int flags, int rssi, byte[] payload) {
    var b = new byte[16 + payload.Length];
    BitConverter.GetBytes(seq).CopyTo(b, 0); BitConverter.GetBytes(txMs).CopyTo(b, 4);
    BitConverter.GetBytes((ushort)rate).CopyTo(b, 8); b[10] = (byte)codec; b[11] = (byte)flags; b[12] = (byte)(sbyte)rssi; b[13] = 0;
    BitConverter.GetBytes((ushort)payload.Length).CopyTo(b, 14); payload.CopyTo(b, 16);
    return b;
  }
  public static byte[] Frame(string magic, byte[] payload) {
    var b = new byte[8 + payload.Length]; Encoding.ASCII.GetBytes(magic).CopyTo(b, 0);
    BitConverter.GetBytes(payload.Length).CopyTo(b, 4); payload.CopyTo(b, 8); return b;
  }
  public static XAudioFrame ParseAudio(byte[] b, int off, int len) {
    if (len < 16) return null;
    var f = new XAudioFrame();
    f.Seq = BitConverter.ToUInt32(b, off); f.TxMs = BitConverter.ToUInt32(b, off + 4);
    f.Rate = BitConverter.ToUInt16(b, off + 8); f.Codec = b[off + 10]; f.Flags = b[off + 11]; f.Rssi = (sbyte)b[off + 12];
    f.NBytes = Math.Min(BitConverter.ToUInt16(b, off + 14), len - 16);
    if (f.Codec > 3 || f.Rate < 1000) return null;
    f.Pcm = XCodec.Decode(f.Codec, b, off + 16, f.NBytes, f.Flags);
    return f;
  }
}

// ============================================================================
//  Analysis (pure functions on PCM16)
// ============================================================================
public static class XAnalysis {
  const double FS = 32768.0, AES = 3.0103;
  static double Db(double p) { return p > 0 ? 10 * Math.Log10(p) : -200; }
  public static double LevelDb(short[] x) {
    if (x.Length == 0) return double.NaN; double s = 0; foreach (short v in x) s += (double)v * v;
    return Db(s / x.Length / (FS * FS)) + AES;
  }
  public static double PeakDb(short[] x) {
    int m = 0; foreach (short v in x) { int a = Math.Abs((int)v); if (a > m) m = a; }
    return x.Length == 0 ? double.NaN : (m == 0 ? -200 : 20 * Math.Log10(m / FS));
  }
  public static double Dc(short[] x) { if (x.Length == 0) return double.NaN; double s = 0; foreach (short v in x) s += v; return s / x.Length; }
  public static int Clips(short[] x) { int c = 0; foreach (short v in x) if (v >= 32767 || v <= -32767) c++; return c; }
  // quietest 10 % of 50 ms blocks
  public static double FloorDb(short[] x, int rate) {
    int bl = Math.Max(1, rate / 20), nb = x.Length / bl;
    if (nb == 0) return LevelDb(x);
    var p = new double[nb];
    for (int b = 0; b < nb; b++) { double s = 0; for (int i = b * bl; i < (b + 1) * bl; i++) s += (double)x[i] * x[i]; p[b] = s / bl; }
    Array.Sort(p); int k = Math.Max(1, nb / 10); double t = 0; for (int i = 0; i < k; i++) t += p[i];
    return Db(t / k / (FS * FS)) + AES;
  }
  public static int MaxErr(short[] a, short[] b) { int m = 0, n = Math.Min(a.Length, b.Length); for (int i = 0; i < n; i++) m = Math.Max(m, Math.Abs(a[i] - b[i])); return m; }
  public static double ErrSnr(short[] a, short[] b) {
    double s = 0, e = 0; int n = Math.Min(a.Length, b.Length);
    for (int i = 0; i < n; i++) { s += (double)a[i] * a[i]; double d = a[i] - b[i]; e += d * d; }
    return e == 0 ? 200 : 10 * Math.Log10(s / e);
  }

  // ---- FFT ----
  public static void Fft(double[] re, double[] im) {
    int n = re.Length;
    for (int i = 1, j = 0; i < n; i++) {
      int bit = n >> 1; for (; (j & bit) != 0; bit >>= 1) j ^= bit; j ^= bit;
      if (i < j) { double t = re[i]; re[i] = re[j]; re[j] = t; t = im[i]; im[i] = im[j]; im[j] = t; }
    }
    for (int len = 2; len <= n; len <<= 1) {
      double ang = -2 * Math.PI / len, wr = Math.Cos(ang), wi = Math.Sin(ang);
      for (int i = 0; i < n; i += len) {
        double cr = 1, ci = 0;
        for (int k = 0; k < len / 2; k++) {
          int a = i + k, b = a + len / 2;
          double xr = re[b] * cr - im[b] * ci, xi = re[b] * ci + im[b] * cr;
          re[b] = re[a] - xr; im[b] = im[a] - xi; re[a] += xr; im[a] += xi;
          double t = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = t;
        }
      }
    }
  }
  // Blackman-Harris power spectrum of x[off .. off+n), n power of two
  static double[] Power(short[] x, int off, int n) {
    var re = new double[n]; var im = new double[n];
    for (int i = 0; i < n; i++) {
      double w = 0.35875 - 0.48829 * Math.Cos(2 * Math.PI * i / n) + 0.14128 * Math.Cos(4 * Math.PI * i / n) - 0.01168 * Math.Cos(6 * Math.PI * i / n);
      re[i] = x[off + i] / FS * w;
    }
    Fft(re, im);
    var p = new double[n / 2]; for (int i = 0; i < n / 2; i++) p[i] = re[i] * re[i] + im[i] * im[i];
    return p;
  }
  static int Pow2Below(int n, int cap) { int p = 1; while (p * 2 <= n && p * 2 <= cap) p *= 2; return p; }
  static double Band(double[] p, int k, int w) { double s = 0; for (int i = Math.Max(1, k - w); i <= Math.Min(p.Length - 1, k + w); i++) s += p[i]; return s; }
  static int Peak(double[] p, int lo, int hi) { int k = lo; for (int i = lo; i <= hi && i < p.Length; i++) if (p[i] > p[k]) k = i; return k; }
  const int W = 6;   // half width of the Blackman-Harris main lobe (+ margin) in bins

  // spectral SNR of a tone: fundamental / (everything except DC, fundamental, harmonics 2..5)
  public static double SnrTone(short[] x, int rate, double f0) { double snr, thd; ToneStats(x, rate, f0, out snr, out thd); return snr; }
  public static double ThdPct(short[] x, int rate, double f0) { double snr, thd; ToneStats(x, rate, f0, out snr, out thd); return thd; }
  static void ToneStats(short[] x, int rate, double f0, out double snr, out double thd) {
    snr = double.NaN; thd = double.NaN;
    if (x.Length < 1024) return;
    int n = Pow2Below(x.Length, 65536);
    double[] p = Power(x, (x.Length - n) / 2, n);
    double bin = (double)rate / n;
    int k0 = Peak(p, (int)(f0 * 0.9 / bin), (int)(f0 * 1.1 / bin) + 1);
    double fund = Band(p, k0, W), harm = 0, total = 0;
    for (int i = W + 1; i < p.Length; i++) total += p[i];
    for (int h = 2; h <= 5; h++) {
      int kh = k0 * h; if (kh + W >= p.Length) break;
      harm += Band(p, Peak(p, kh - 2, kh + 2), W);
    }
    double noise = total - fund - harm;
    if (fund <= 0) return;
    snr = noise > 0 ? 10 * Math.Log10(fund / noise) : 200;
    thd = 100 * Math.Sqrt(harm / fund);
  }

  public static readonly int[] FrPoints = { 125, 250, 500, 1000, 2000, 4000, 6000 };
  // sweep response: per block (~100 ms, half overlap) dominant frequency + RMS; per point the loudest block
  // within 1/6 octave; dB relative to 1 kHz. Point missing (null) when the sweep never got there.
  public static Dictionary<string, object> FreqResponse(short[] x, int rate) {
    var res = new Dictionary<string, object>();
    int n = Pow2Below(Math.Max(256, rate / 10) * 2 - 1, 8192);
    var best = new double[FrPoints.Length];
    for (int off = 0; off + n <= x.Length; off += n / 2) {
      double[] p = Power(x, off, n);
      int k = Peak(p, 2, p.Length - 1);
      double f = (double)k * rate / n, s = 0;
      for (int i = off; i < off + n; i++) s += (double)x[i] * x[i];
      for (int j = 0; j < FrPoints.Length; j++)
        if (Math.Abs(Math.Log(f / FrPoints[j], 2)) < 1.0 / 6 && s > best[j]) best[j] = s;
    }
    double r = best[3];
    for (int j = 0; j < FrPoints.Length; j++)
      res[FrPoints[j].ToString()] = (r > 0 && best[j] > 0 && FrPoints[j] < rate / 2) ? (object)Math.Round(10 * Math.Log10(best[j] / r), 2) : null;
    return res;
  }

  public static object Num(double d) { return (double.IsNaN(d) || double.IsInfinity(d)) ? null : (object)Math.Round(d, 3); }

  // all audio metrics of one recording. signal: tone1k (or src=tone) -> SNR/THD spectral; sweep -> freq response
  public static Dictionary<string, object> Analyze(short[] x, int rate, string signal) {
    var m = new Dictionary<string, object>();
    bool any = x != null && x.Length > 0;
    if (!any) x = new short[0];
    double lv = LevelDb(x), fl = FloorDb(x, rate);
    m["seconds"] = Num(rate > 0 ? (double)x.Length / rate : 0);
    m["levelDb"] = any ? Num(lv) : null;
    m["peakDb"] = any ? Num(PeakDb(x)) : null;
    m["floorDb"] = any ? Num(fl) : null;
    m["dc"] = any ? Num(Dc(x)) : null;
    m["clips"] = Clips(x);
    m["snrDb"] = null; m["thdPct"] = null; m["fr"] = null;
    if (!any) return m;
    if (signal == "tone1k" || signal == "tone") { double s, t; ToneStats(x, rate, 1000, out s, out t); m["snrDb"] = Num(s); m["thdPct"] = Num(t); }
    else m["snrDb"] = Num(lv - fl);
    if (signal == "sweep") m["fr"] = FreqResponse(x, rate);
    return m;
  }
}
