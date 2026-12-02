using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;

namespace AppLockWindows
{
    public sealed class FaceBox
    {
        public int X { get; set; }
        public int Y { get; set; }
        public int Width { get; set; }
        public int Height { get; set; }
        public double Confidence { get; set; }
    }

    public sealed class FaceAnalysisResult
    {
        public bool FaceDetected { get; set; }
        public int DetectedCount { get; set; }
        public double QualityScore { get; set; }
        public double[] TextureDescriptor { get; set; }
        public double[] AppearanceDescriptor { get; set; }
        public double[] GeometricDescriptor { get; set; }
        public string StatusHint { get; set; }

        public FaceAnalysisResult()
        {
            StatusHint = "Position face in front of camera";
        }
    }

    public sealed class FaceMatchResult
    {
        public bool Matched { get; set; }
        public double SimilarityScore { get; set; }
        public string BestPoseLabel { get; set; }
        public string EngineUsed { get; set; }

        public FaceMatchResult()
        {
            EngineUsed = "Windows Eyes-Nose-Ears-Mouth Biometric Fusion";
        }
    }

    public sealed class BestFaceEvaluation
    {
        public FaceAnalysisResult Analysis { get; set; }
        public FaceMatchResult Match { get; set; }
        public int DetectedFacesCount { get; set; }
    }

    public static class WinBiometrics
    {
        private const int WorkMaxDim = 192;

        public static BestFaceEvaluation EvaluateImageBytes(byte[] imageBytes, EnrolledOwnerProfile profile, double threshold)
        {
            var empty = new BestFaceEvaluation();
            empty.Analysis = new FaceAnalysisResult();
            empty.Match = new FaceMatchResult();
            empty.DetectedFacesCount = 0;

            if (imageBytes == null || imageBytes.Length < 64)
            {
                empty.Analysis.StatusHint = "No camera frame received";
                return empty;
            }

            List<FaceAnalysisResult> candidates = AnalyzeAllFaces(imageBytes);
            if (candidates.Count == 0)
            {
                empty.Analysis.StatusHint = "No clear face detected in front of camera";
                return empty;
            }

            FaceAnalysisResult bestAnalysis = candidates[0];
            FaceMatchResult bestMatch = Match(bestAnalysis, profile, threshold);

            for (int i = 1; i < candidates.Count; i++)
            {
                FaceMatchResult candidateMatch = Match(candidates[i], profile, threshold);
                if (candidateMatch.Matched && (!bestMatch.Matched || candidateMatch.SimilarityScore > bestMatch.SimilarityScore))
                {
                    bestAnalysis = candidates[i];
                    bestMatch = candidateMatch;
                }
                else if (!bestMatch.Matched && candidateMatch.SimilarityScore > bestMatch.SimilarityScore)
                {
                    bestAnalysis = candidates[i];
                    bestMatch = candidateMatch;
                }
            }

            bestAnalysis.DetectedCount = candidates.Count;
            var result = new BestFaceEvaluation();
            result.Analysis = bestAnalysis;
            result.Match = bestMatch;
            result.DetectedFacesCount = candidates.Count;
            return result;
        }

        public static List<FaceAnalysisResult> AnalyzeAllFaces(byte[] imageBytes)
        {
            var results = new List<FaceAnalysisResult>();
            if (imageBytes == null || imageBytes.Length < 64)
            {
                return results;
            }

            try
            {
                using (var ms = new MemoryStream(imageBytes))
                using (var rawBmp = new Bitmap(ms))
                {
                    int w = rawBmp.Width;
                    int h = rawBmp.Height;
                    if (w < 40 || h < 40)
                    {
                        return results;
                    }

                    double scale = Math.Min(1.0, (double)WorkMaxDim / Math.Max(w, h));
                    int sw = Math.Max(48, (int)Math.Round(w * scale));
                    int sh = Math.Max(48, (int)Math.Round(h * scale));

                    byte[] rgb;
                    using (var resized = new Bitmap(sw, sh, PixelFormat.Format24bppRgb))
                    {
                        using (Graphics g = Graphics.FromImage(resized))
                        {
                            g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
                            g.DrawImage(rawBmp, 0, 0, sw, sh);
                        }
                        rgb = ExtractRgbBytes(resized, sw, sh);
                    }

                    double[] luma = new double[sw * sh];
                    for (int i = 0; i < sw * sh; i++)
                    {
                        int idx = i * 3;
                        double b = rgb[idx];
                        double gr = rgb[idx + 1];
                        double r = rgb[idx + 2];
                        luma[i] = 0.299 * r + 0.587 * gr + 0.114 * b;
                    }

                    List<FaceBox> boxes = DetectCandidateBoxes(rgb, luma, sw, sh);
                    for (int i = 0; i < boxes.Count && i < 4; i++)
                    {
                        FaceAnalysisResult analyzed = ExtractFromBox(luma, sw, sh, boxes[i]);
                        if (analyzed != null)
                        {
                            results.Add(analyzed);
                        }
                    }

                    // Fallback center head region only if image clearly has rich face contrast & gradient (never blank frame)
                    if (results.Count == 0)
                    {
                        int cw = (int)(sw * 0.44);
                        int ch = (int)(sh * 0.62);
                        var centerBox = new FaceBox();
                        centerBox.X = (sw - cw) / 2;
                        centerBox.Y = Math.Max(0, (int)(sh * 0.16));
                        centerBox.Width = cw;
                        centerBox.Height = Math.Min(sh - centerBox.Y, ch);
                        centerBox.Confidence = 0.55;

                        FaceAnalysisResult fallback = ExtractFromBox(luma, sw, sh, centerBox);
                        if (fallback != null && fallback.QualityScore >= 0.28)
                        {
                            results.Add(fallback);
                        }
                    }
                }
            }
            catch
            {
                return results;
            }

            return results;
        }

        public static FaceMatchResult Match(FaceAnalysisResult analysis, EnrolledOwnerProfile profile, double threshold)
        {
            var failed = new FaceMatchResult();
            if (analysis == null || !analysis.FaceDetected || profile == null || profile.Templates == null || profile.Templates.Count == 0)
            {
                return failed;
            }
            if (analysis.TextureDescriptor == null || analysis.AppearanceDescriptor == null || analysis.GeometricDescriptor == null)
            {
                return failed;
            }

            double bestScore = 0.0;
            string bestPose = null;
            bool bestGates = false;

            var candidateScores = new List<double>();
            for (int i = 0; i < profile.Templates.Count; i++)
            {
                EnrolledFaceTemplate tpl = profile.Templates[i];
                if (tpl.TextureDescriptor == null || tpl.AppearanceDescriptor == null || tpl.GeometricDescriptor == null)
                {
                    continue;
                }
                if (tpl.TextureDescriptor.Length != analysis.TextureDescriptor.Length ||
                    tpl.AppearanceDescriptor.Length != analysis.AppearanceDescriptor.Length ||
                    tpl.GeometricDescriptor.Length != analysis.GeometricDescriptor.Length)
                {
                    continue;
                }

                double texSim = CosineSimilarity(analysis.TextureDescriptor, tpl.TextureDescriptor);
                double appSim = CosineSimilarity(analysis.AppearanceDescriptor, tpl.AppearanceDescriptor);
                double geoDist = CalibratedDistanceSimilarity(analysis.GeometricDescriptor, tpl.GeometricDescriptor, 0.065);

                double calTex = Clamp01((texSim - 0.42) / 0.44);
                double calApp = Clamp01((appSim - 0.55) / 0.35);
                double fused = 0.48 * calTex + 0.34 * calApp + 0.18 * geoDist;
                bool gates = texSim >= 0.58 && appSim >= 0.68 && geoDist >= 0.40;

                candidateScores.Add(fused);
                if (gates && (!bestGates || fused > bestScore))
                {
                    bestGates = true;
                    bestScore = fused;
                    bestPose = tpl.PoseLabel;
                }
                else if (!bestGates && fused > bestScore)
                {
                    bestScore = fused;
                    bestPose = tpl.PoseLabel;
                }
            }

            if (candidateScores.Count == 0)
            {
                return failed;
            }

            candidateScores.Sort();
            candidateScores.Reverse();
            double effectiveScore = candidateScores.Count >= 2
                ? (candidateScores[0] * 0.68 + candidateScores[1] * 0.32)
                : candidateScores[0];

            double finalScore = bestGates ? effectiveScore : Math.Min(effectiveScore, 0.58);
            var res = new FaceMatchResult();
            res.Matched = bestGates && finalScore >= threshold;
            res.SimilarityScore = finalScore;
            res.BestPoseLabel = bestPose;
            return res;
        }

        private static byte[] ExtractRgbBytes(Bitmap bmp, int w, int h)
        {
            var rect = new Rectangle(0, 0, w, h);
            BitmapData data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
            try
            {
                int stride = data.Stride;
                byte[] raw = new byte[stride * h];
                Marshal.Copy(data.Scan0, raw, 0, raw.Length);
                byte[] packed = new byte[w * h * 3];
                for (int y = 0; y < h; y++)
                {
                    Buffer.BlockCopy(raw, y * stride, packed, y * w * 3, w * 3);
                }
                return packed;
            }
            finally
            {
                bmp.UnlockBits(data);
            }
        }

        private static List<FaceBox> DetectCandidateBoxes(byte[] rgb, double[] luma, int w, int h)
        {
            int grid = 4;
            int gw = w / grid;
            int gh = h / grid;
            bool[,] skinMask = new bool[gh, gw];

            for (int gy = 0; gy < gh; gy++)
            {
                for (int gx = 0; gx < gw; gx++)
                {
                    int skinHits = 0;
                    double edgeSum = 0.0;
                    int pxCount = 0;

                    for (int dy = 0; dy < grid; dy++)
                    {
                        int py = gy * grid + dy;
                        for (int dx = 0; dx < grid; dx++)
                        {
                            int px = gx * grid + dx;
                            int p = py * w + px;
                            int idx = p * 3;
                            double b = rgb[idx];
                            double g = rgb[idx + 1];
                            double r = rgb[idx + 2];

                            double yv = 0.299 * r + 0.587 * g + 0.114 * b;
                            double cb = 128.0 - 0.168736 * r - 0.331264 * g + 0.5 * b;
                            double cr = 128.0 + 0.5 * r - 0.418688 * g - 0.081312 * b;

                            bool isSkin = yv > 32.0 && cb >= 74.0 && cb <= 136.0 && cr >= 130.0 && cr <= 182.0 && r > b;
                            if (isSkin)
                            {
                                skinHits++;
                            }
                            if (px + 1 < w && py + 1 < h)
                            {
                                edgeSum += Math.Abs(luma[p + 1] - luma[p]) + Math.Abs(luma[p + w] - luma[p]);
                            }
                            pxCount++;
                        }
                    }

                    skinMask[gy, gx] = skinHits >= (pxCount / 2) && (edgeSum / Math.Max(1, pxCount)) >= 1.5;
                }
            }

            bool[,] visited = new bool[gh, gw];
            var rawBoxes = new List<FaceBox>();
            int[] dxs = new int[] { 1, -1, 0, 0 };
            int[] dys = new int[] { 0, 0, 1, -1 };

            for (int sy = 0; sy < gh; sy++)
            {
                for (int sx = 0; sx < gw; sx++)
                {
                    if (!skinMask[sy, sx] || visited[sy, sx])
                    {
                        continue;
                    }

                    var qx = new Queue<int>();
                    var qy = new Queue<int>();
                    qx.Enqueue(sx);
                    qy.Enqueue(sy);
                    visited[sy, sx] = true;

                    int minX = sx, maxX = sx, minY = sy, maxY = sy, area = 0;
                    while (qx.Count > 0)
                    {
                        int cx = qx.Dequeue();
                        int cy = qy.Dequeue();
                        area++;
                        if (cx < minX) minX = cx;
                        if (cx > maxX) maxX = cx;
                        if (cy < minY) minY = cy;
                        if (cy > maxY) maxY = cy;

                        for (int k = 0; k < 4; k++)
                        {
                            int nx = cx + dxs[k];
                            int ny = cy + dys[k];
                            if (nx >= 0 && nx < gw && ny >= 0 && ny < gh && !visited[ny, nx] && skinMask[ny, nx])
                            {
                                visited[ny, nx] = true;
                                qx.Enqueue(nx);
                                qy.Enqueue(ny);
                            }
                        }
                    }

                    int bw = (maxX - minX + 1) * grid;
                    int bh = (maxY - minY + 1) * grid;
                    if (area >= 12 && bw >= 24 && bh >= 28 && bw <= (int)(w * 0.92))
                    {
                        double ratio = (double)bh / Math.Max(1, bw);
                        if (ratio >= 0.75 && ratio <= 2.35)
                        {
                            int padX = (int)(bw * 0.08);
                            int padY = (int)(bh * 0.08);
                            var box = new FaceBox();
                            box.X = Math.Max(0, minX * grid - padX);
                            box.Y = Math.Max(0, minY * grid - padY);
                            box.Width = Math.Min(w - box.X, bw + padX * 2);
                            box.Height = Math.Min(h - box.Y, bh + padY * 2);
                            box.Confidence = Math.Min(1.0, area / 60.0);
                            rawBoxes.Add(box);
                        }
                    }
                }
            }

            rawBoxes.Sort(delegate(FaceBox a, FaceBox b) { return b.Confidence.CompareTo(a.Confidence); });
            return rawBoxes;
        }

        private static bool IsTargetFacialFeaturePixel(int x, int y, int n)
        {
            double nx = (x + 0.5) / n;
            double ny = (y + 0.5) / n;

            // Left Eye, Right Eye, Nose, Mouth, Left Ear, Right Ear (ignores hair, forehead, chin/neck, clothes, background)
            return InsideEllipse(nx, ny, 0.30, 0.34, 0.14, 0.09)
                || InsideEllipse(nx, ny, 0.70, 0.34, 0.14, 0.09)
                || InsideEllipse(nx, ny, 0.50, 0.50, 0.12, 0.17)
                || InsideEllipse(nx, ny, 0.50, 0.74, 0.18, 0.10)
                || InsideEllipse(nx, ny, 0.08, 0.43, 0.08, 0.17)
                || InsideEllipse(nx, ny, 0.92, 0.43, 0.08, 0.17);
        }

        private static bool InsideEllipse(double x, double y, double cx, double cy, double rx, double ry)
        {
            double dx = (x - cx) / rx;
            double dy = (y - cy) / ry;
            return (dx * dx + dy * dy) <= 1.0;
        }

        private static FaceAnalysisResult ExtractFromBox(double[] luma, int imgW, int imgH, FaceBox box)
        {
            if (box.Width < 20 || box.Height < 20)
            {
                return null;
            }

            // Resample box to canonical 80x80 grayscale patch focusing strictly on Eyes, Nose, Ears, and Mouth
            const int N = 80;
            double[] rawPatch = new double[N * N];
            bool[] featureMask = new bool[N * N];
            double sum = 0.0;
            double sumSq = 0.0;
            int maskedCount = 0;
            double gradSum = 0.0;

            for (int py = 0; py < N; py++)
            {
                double sy = box.Y + ((py + 0.5) / N) * box.Height;
                int y0 = Math.Max(0, Math.Min(imgH - 1, (int)Math.Floor(sy)));
                int y1 = Math.Max(0, Math.Min(imgH - 1, y0 + 1));
                double wy = sy - y0;

                for (int px = 0; px < N; px++)
                {
                    double sx = box.X + ((px + 0.5) / N) * box.Width;
                    int x0 = Math.Max(0, Math.Min(imgW - 1, (int)Math.Floor(sx)));
                    int x1 = Math.Max(0, Math.Min(imgW - 1, x0 + 1));
                    double wx = sx - x0;

                    double v00 = luma[y0 * imgW + x0];
                    double v10 = luma[y0 * imgW + x1];
                    double v01 = luma[y1 * imgW + x0];
                    double v11 = luma[y1 * imgW + x1];
                    double val = (v00 * (1.0 - wx) + v10 * wx) * (1.0 - wy) + (v01 * (1.0 - wx) + v11 * wx) * wy;

                    int idx = py * N + px;
                    rawPatch[idx] = val;
                    bool active = IsTargetFacialFeaturePixel(px, py, N);
                    featureMask[idx] = active;
                    if (active)
                    {
                        sum += val;
                        sumSq += val * val;
                        maskedCount++;
                    }
                }
            }

            double count = Math.Max(1, maskedCount);
            double mean = sum / count;
            double variance = Math.Max(0.0, (sumSq / count) - (mean * mean));
            double stdDev = Math.Sqrt(variance);
            if (stdDev < 9.5)
            {
                return null;
            }

            double[] norm = new double[N * N];
            for (int i = 0; i < N * N; i++)
            {
                if (featureMask[i])
                {
                    norm[i] = Math.Max(-3.0, Math.Min(3.0, (rawPatch[i] - mean) / stdDev));
                }
                else
                {
                    norm[i] = 0.0;
                }
            }

            int activeGradCount = 0;
            for (int y = 1; y < N - 1; y++)
            {
                for (int x = 1; x < N - 1; x++)
                {
                    int p = y * N + x;
                    if (!featureMask[p]) continue;
                    gradSum += Math.Abs(norm[p + 1] - norm[p - 1]) + Math.Abs(norm[p + N] - norm[p - N]);
                    activeGradCount++;
                }
            }
            double avgGrad = gradSum / Math.Max(1, activeGradCount);
            if (avgGrad < 0.16)
            {
                return null;
            }

            double quality = Math.Min(1.0, (avgGrad * 0.9) * (Math.Min(stdDev, 45.0) / 45.0) * (box.Confidence + 0.35));

            // 1. Texture descriptor: 4x4 grid x 16 CS-LBP strictly over active Eyes/Nose/Ears/Mouth pixels (256-dim) + 16x16 masked shading (256-dim)
            var texVec = new List<double>(512);
            const int GridCount = 4;
            int cellSize = N / GridCount;
            for (int gy = 0; gy < GridCount; gy++)
            {
                for (int gx = 0; gx < GridCount; gx++)
                {
                    double[] hist = new double[16];
                    int yStart = Math.Max(2, gy * cellSize);
                    int yEnd = Math.Min(N - 2, (gy + 1) * cellSize);
                    int xStart = Math.Max(2, gx * cellSize);
                    int xEnd = Math.Min(N - 2, (gx + 1) * cellSize);

                    for (int y = yStart; y < yEnd; y++)
                    {
                        for (int x = xStart; x < xEnd; x++)
                        {
                            if (!featureMask[y * N + x]) continue;
                            int code = 0;
                            if (norm[y * N + (x + 2)] - norm[y * N + (x - 2)] > 0.03) code |= 1;
                            if (norm[(y - 2) * N + (x + 2)] - norm[(y + 2) * N + (x - 2)] > 0.03) code |= 2;
                            if (norm[(y - 2) * N + x] - norm[(y + 2) * N + x] > 0.03) code |= 4;
                            if (norm[(y - 2) * N + (x - 2)] - norm[(y + 2) * N + (x + 2)] > 0.03) code |= 8;
                            hist[code] += 1.0;
                        }
                    }

                    double[] normedHist = L2Normalize(hist);
                    texVec.AddRange(normedHist);
                }
            }

            double[] patch16 = new double[256];
            int block5 = 5;
            for (int py = 0; py < 16; py++)
            {
                for (int px = 0; px < 16; px++)
                {
                    double blockAvg = 0.0;
                    for (int dy = 0; dy < block5; dy++)
                    {
                        for (int dx = 0; dx < block5; dx++)
                        {
                            blockAvg += norm[(py * block5 + dy) * N + (px * block5 + dx)];
                        }
                    }
                    patch16[py * 16 + px] = blockAvg / 25.0;
                }
            }
            texVec.AddRange(L2Normalize(patch16));

            // 2. Appearance HOG descriptor: 4x4 grid x 8 orientation bins strictly over active Eyes/Nose/Ears/Mouth pixels (128-dim)
            var hogVec = new List<double>(128);
            for (int gy = 0; gy < 4; gy++)
            {
                for (int gx = 0; gx < 4; gx++)
                {
                    double[] obins = new double[8];
                    int yStart = Math.Max(1, gy * cellSize);
                    int yEnd = Math.Min(N - 1, (gy + 1) * cellSize);
                    int xStart = Math.Max(1, gx * cellSize);
                    int xEnd = Math.Min(N - 1, (gx + 1) * cellSize);

                    for (int y = yStart; y < yEnd; y++)
                    {
                        for (int x = xStart; x < xEnd; x++)
                        {
                            if (!featureMask[y * N + x]) continue;
                            double gxVal = norm[y * N + (x + 1)] - norm[y * N + (x - 1)];
                            double gyVal = norm[(y + 1) * N + x] - norm[(y - 1) * N + x];
                            double mag = Math.Sqrt(gxVal * gxVal + gyVal * gyVal);
                            double angle = Math.Atan2(gyVal, gxVal);
                            if (angle < 0) angle += Math.PI;
                            int bin = ((int)Math.Floor((angle / Math.PI) * 8.0)) % 8;
                            obins[bin] += mag;
                        }
                    }
                    hogVec.AddRange(L2Normalize(obins));
                }
            }

            // 3. Geometric & structural profile ratios measured exclusively within Eyes, Nose, Ears, and Mouth bands (16-dim)
            double[] geo = new double[16];
            geo[0] = Clamp01((double)box.Height / Math.Max(1, box.Width) / 2.2);
            // Bands centered on: Eyes (y=20..34), Nose (y=29..54), Mouth (y=51..67), Ears (y=20..49)
            int[,] yBands = new int[,] { { 20, 27 }, { 27, 34 }, { 32, 42 }, { 42, 52 }, { 52, 60 }, { 60, 67 }, { 24, 38 }, { 38, 52 } };
            for (int b = 0; b < 8; b++)
            {
                double bandSum = 0.0;
                int bandCnt = 0;
                for (int y = yBands[b, 0]; y < yBands[b, 1]; y++)
                {
                    for (int x = 0; x < N; x++)
                    {
                        int p = y * N + x;
                        if (featureMask[p])
                        {
                            bandSum += norm[p];
                            bandCnt++;
                        }
                    }
                }
                geo[1 + b] = bandCnt > 0 ? (bandSum / bandCnt) : 0.0;
            }
            int[,] xBands = new int[,] { { 0, 12 }, { 12, 24 }, { 24, 34 }, { 34, 46 }, { 46, 56 }, { 56, 68 }, { 68, 80 } };
            for (int c = 0; c < 7; c++)
            {
                double colSum = 0.0;
                int colCnt = 0;
                for (int y = 20; y < 68; y++)
                {
                    for (int x = xBands[c, 0]; x < xBands[c, 1]; x++)
                    {
                        int p = y * N + x;
                        if (featureMask[p])
                        {
                            colSum += norm[p];
                            colCnt++;
                        }
                    }
                }
                geo[9 + c] = colCnt > 0 ? (colSum / colCnt) : 0.0;
            }

            var result = new FaceAnalysisResult();
            result.FaceDetected = true;
            result.DetectedCount = 1;
            result.QualityScore = quality;
            result.TextureDescriptor = L2Normalize(texVec.ToArray());
            result.AppearanceDescriptor = L2Normalize(hogVec.ToArray());
            result.GeometricDescriptor = L2Normalize(geo);
            result.StatusHint = quality >= 0.30 ? "Face aligned" : "Improve lighting slightly";
            return result;
        }

        public static double CosineSimilarity(double[] a, double[] b)
        {
            if (a == null || b == null || a.Length == 0 || a.Length != b.Length)
            {
                return 0.0;
            }
            double dot = 0.0, ma = 0.0, mb = 0.0;
            for (int i = 0; i < a.Length; i++)
            {
                dot += a[i] * b[i];
                ma += a[i] * a[i];
                mb += b[i] * b[i];
            }
            double denom = Math.Sqrt(ma) * Math.Sqrt(mb);
            if (denom <= 1e-9) return 0.0;
            return Math.Max(-1.0, Math.Min(1.0, dot / denom));
        }

        public static double CalibratedDistanceSimilarity(double[] a, double[] b, double scale)
        {
            if (a == null || b == null || a.Length == 0 || a.Length != b.Length)
            {
                return 0.0;
            }
            double distSq = 0.0;
            for (int i = 0; i < a.Length; i++)
            {
                double d = a[i] - b[i];
                distSq += d * d;
            }
            return Math.Exp(-distSq / scale);
        }

        private static double[] L2Normalize(double[] vec)
        {
            double norm = 0.0;
            for (int i = 0; i < vec.Length; i++)
            {
                norm += vec[i] * vec[i];
            }
            double mag = Math.Sqrt(norm);
            var outVec = new double[vec.Length];
            if (mag <= 1e-9)
            {
                return outVec;
            }
            for (int i = 0; i < vec.Length; i++)
            {
                outVec[i] = vec[i] / mag;
            }
            return outVec;
        }

        private static double Clamp01(double v)
        {
            if (v < 0.0) return 0.0;
            if (v > 1.0) return 1.0;
            return v;
        }
    }
}
