// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct MediaArtworkTheme: Equatable, Sendable {
    struct ThemeStop: Equatable, Sendable {
        let hue: CGFloat
        let saturation: CGFloat
        let brightness: CGFloat
    }

    let stops: [ThemeStop]
    let darkColors: [Color]
    let lightColors: [Color]
    let darkChip: Color
    let lightChip: Color

    init(stops: [ThemeStop]) {
        self.stops = stops
        self.darkColors = stops.enumerated().map { i, stop in
            let baseB = 0.34 + Double(i) * 0.045
            let adaptiveOffset = (Double(stop.brightness) - 0.55) * 0.06
            let targetBrightness = min(0.48, max(0.31, baseB + adaptiveOffset))
            let targetSaturation = min(0.86, Double(stop.saturation) * 1.02)
            return Color(hue: Double(stop.hue), saturation: targetSaturation, brightness: targetBrightness)
        }
        self.lightColors = stops.enumerated().map { i, stop in
            let baseB = 0.85 - Double(i) * 0.032
            let adaptiveOffset = (Double(stop.brightness) - 0.60) * 0.04
            let targetBrightness = min(0.88, max(0.75, baseB + adaptiveOffset))
            let targetSaturation = min(0.64, Double(stop.saturation) * 0.88)
            return Color(hue: Double(stop.hue), saturation: targetSaturation, brightness: targetBrightness)
        }
        if let primary = stops.first {
            let chipSat = min(0.88, Double(primary.saturation) * 1.05)
            self.darkChip = Color(hue: Double(primary.hue), saturation: chipSat, brightness: 0.78)
            self.lightChip = Color(hue: Double(primary.hue), saturation: chipSat, brightness: 0.46)
        } else {
            self.darkChip = Color.primary
            self.lightChip = Color.primary
        }
    }

    private static let cacheLock = NSLock()
    private struct CachedTheme {
        weak var image: NSImage?
        let theme: MediaArtworkTheme
    }
    private nonisolated(unsafe) static var pathCache: [String: CachedTheme] = [:]
    private nonisolated(unsafe) static var pathOrder: [String] = []
    private nonisolated(unsafe) static var imageCache: [ObjectIdentifier: CachedTheme] = [:]
    private nonisolated(unsafe) static var imageOrder: [ObjectIdentifier] = []

    nonisolated static func cached(for path: String) -> Self? {
        guard !path.isEmpty else { return nil }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return pathCache[path]?.theme
    }

    @discardableResult
    nonisolated static func update(for path: String, image: NSImage) -> Self? {
        cacheLock.lock()
        if !path.isEmpty {
            pathCache.removeValue(forKey: path)
            pathOrder.removeAll { $0 == path }
        }
        cacheLock.unlock()
        return resolve(for: path, image: image)
    }

    nonisolated static func resolve(for path: String, image: NSImage) -> Self? {
        let imgKey = ObjectIdentifier(image)
        cacheLock.lock()
        if !path.isEmpty, let hit = pathCache[path], hit.image === image {
            cacheLock.unlock()
            return hit.theme
        }
        if let hit = imageCache[imgKey], hit.image === image {
            if !path.isEmpty {
                pathCache[path] = hit
                pathOrder.removeAll { $0 == path }
                pathOrder.append(path)
                while pathOrder.count > 128 {
                    pathCache.removeValue(forKey: pathOrder.removeFirst())
                }
            }
            cacheLock.unlock()
            return hit.theme
        }
        cacheLock.unlock()

        guard let computed = extract(image) else { return nil }
        cacheLock.lock()
        let entry = CachedTheme(image: image, theme: computed)
        imageCache[imgKey] = entry
        imageOrder.removeAll { $0 == imgKey }
        imageOrder.append(imgKey)
        while imageOrder.count > 128 {
            let oldest = imageOrder.removeFirst()
            imageCache.removeValue(forKey: oldest)
        }
        if !path.isEmpty {
            pathCache[path] = entry
            pathOrder.removeAll { $0 == path }
            pathOrder.append(path)
            while pathOrder.count > 128 {
                let oldest = pathOrder.removeFirst()
                pathCache.removeValue(forKey: oldest)
            }
        }
        cacheLock.unlock()
        return computed
    }

    private static func hueDistance(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        let d = abs(a - b)
        return min(d, 1 - d)
    }

    private static func wrapHue(_ h: CGFloat) -> CGFloat {
        let r = h.truncatingRemainder(dividingBy: 1)
        return r < 0 ? r + 1 : r
    }

    nonisolated static func extract(_ image: NSImage) -> Self? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0 else { return nil }

        let aspect = CGFloat(cg.width) / CGFloat(cg.height)
        let isWideSpreadCandidate = aspect >= 1.28
        let gridW = isWideSpreadCandidate ? 64 : 42
        let gridH = 42

        var pixels = [UInt8](repeating: 0, count: gridW * gridH * 4)
        guard let context = CGContext(
            data: &pixels,
            width: gridW,
            height: gridH,
            bitsPerComponent: 8,
            bytesPerRow: gridW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: gridW, height: gridH))

        struct Sample {
            let h: CGFloat
            let s: CGFloat
            let v: CGFloat
            let luma: CGFloat
            let alpha: UInt8
        }

        var samples = [Sample]()
        samples.reserveCapacity(gridW * gridH)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = pixels[i + 3]
            let divisor = CGFloat(max(1, Int(alpha)))
            let r = min(1, max(0, CGFloat(pixels[i]) / divisor))
            let g = min(1, max(0, CGFloat(pixels[i + 1]) / divisor))
            let b = min(1, max(0, CGFloat(pixels[i + 2]) / divisor))
            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let sat: CGFloat = maxC > 0.001 ? (delta / maxC) : 0
            var hue: CGFloat = 0
            if delta > 0.0001 {
                if maxC == r {
                    hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
                } else if maxC == g {
                    hue = ((b - r) / delta) + 2
                } else {
                    hue = ((r - g) / delta) + 4
                }
                hue /= 6
                if hue < 0 { hue += 1 }
            }
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            samples.append(Sample(h: hue, s: sat, v: maxC, luma: luma, alpha: alpha))
        }

        // Detect horizontal CD / DVD / BD full-spread jackets (front + spine + back)
        // and restrict sampling to the front cover half when a central division is present.
        var activeXRange = 0..<gridW
        if isWideSpreadCandidate {
            let midStart = gridW * 44 / 100
            let midEnd = gridW * 56 / 100
            var bestSeamStrength: CGFloat = 0
            for x in midStart...midEnd {
                var verticalContinuity: CGFloat = 0
                var horizontalStep: CGFloat = 0
                for y in 2..<(gridH - 2) {
                    let cur = samples[y * gridW + x]
                    let below = samples[(y + 1) * gridW + x]
                    let left = samples[y * gridW + max(0, x - 2)]
                    let right = samples[y * gridW + min(gridW - 1, x + 2)]
                    let vDiff = abs(cur.luma - below.luma) + hueDistance(cur.h, below.h) * min(cur.s, below.s)
                    let hDiff = abs(left.luma - right.luma) + hueDistance(left.h, right.h) * max(left.s, right.s)
                    verticalContinuity += max(0, 1 - vDiff * 3.2)
                    horizontalStep += min(1, hDiff * 2.2)
                }
                let count = CGFloat(gridH - 4)
                let seamScore = (verticalContinuity / count) * (0.45 + 0.55 * (horizontalStep / count))
                bestSeamStrength = max(bestSeamStrength, seamScore)
            }

            func panelBackCoverPenalty(xRange: Range<Int>) -> (penalty: CGFloat, salience: CGFloat) {
                var bins = [Int: Int]()
                var noisyTransitions: CGFloat = 0
                var barcodeScore: CGFloat = 0
                var chromaticSalience: CGFloat = 0
                var total = 0

                for y in 1..<(gridH - 1) {
                    var rowAlternations = 0
                    for x in xRange {
                        let idx = y * gridW + x
                        let s = samples[idx]
                        guard s.alpha > 128 else { continue }
                        total += 1
                        let hBin = s.s < 0.10 ? 12 : min(11, Int(s.h * 12))
                        let key = hBin * 16 + min(3, Int(s.s * 4)) * 4 + min(3, Int(s.v * 4))
                        bins[key, default: 0] += 1

                        if x + 1 < xRange.upperBound {
                            let next = samples[y * gridW + x + 1]
                            let lumaJump = abs(s.luma - next.luma)
                            let hueJump = hueDistance(s.h, next.h) * max(s.s, next.s)
                            if lumaJump > 0.22 || hueJump > 0.18 {
                                noisyTransitions += 1
                            }
                            // Barcode pattern: lower half, low saturation, sharp horizontal black/white jumps, vertical consistency
                            if y >= gridH / 2, s.s < 0.16, next.s < 0.16, lumaJump > 0.26 {
                                let below = samples[(y + 1) * gridW + x]
                                if abs(s.luma - below.luma) < 0.12 {
                                    rowAlternations += 1
                                }
                            }
                        }

                        if s.v >= 0.28, s.s >= 0.15, s.s * s.v >= 0.11 {
                            chromaticSalience += pow(s.s, 0.85) * pow(s.v, 0.75)
                        }
                    }
                    if rowAlternations >= 5 {
                        barcodeScore += CGFloat(rowAlternations)
                    }
                }

                let denom = CGFloat(max(1, total))
                let maxRectUniformity = CGFloat(bins.values.max() ?? 0) / denom
                let fragmentation = noisyTransitions / denom
                let normalizedBarcode = min(1, barcodeScore / (denom * 0.18))
                // Back covers have either a large flat solid area, high text/thumbnail fragmentation, or a barcode
                let flatPenalty = max(0, maxRectUniformity - 0.48) * 1.45
                let noisePenalty = max(0, fragmentation - 0.22) * 1.15
                let totalPenalty = flatPenalty + noisePenalty + normalizedBarcode * 0.65
                return (totalPenalty, chromaticSalience / denom)
            }

            let leftRange = 0..<(gridW * 47 / 100)
            let rightRange = (gridW * 53 / 100)..<gridW
            let leftEval = panelBackCoverPenalty(xRange: leftRange)
            let rightEval = panelBackCoverPenalty(xRange: rightRange)
            let panelAsymmetry = abs(leftEval.penalty - rightEval.penalty) + abs(leftEval.salience - rightEval.salience)

            if bestSeamStrength >= 0.36 || aspect >= 1.38 || panelAsymmetry >= 0.14 {
                // Standard DVD/BD/CD jacket spreads place the front cover on the right half;
                // choose the side with higher chromatic salience and lower back-cover penalty.
                let leftFrontScore = leftEval.salience - leftEval.penalty
                let rightFrontScore = rightEval.salience - rightEval.penalty + 0.06
                activeXRange = rightFrontScore >= leftFrontScore ? rightRange : leftRange
            }
        }

        let panelMinX = CGFloat(activeXRange.lowerBound)
        let panelSpanX = CGFloat(max(1, activeXRange.count - 1))
        let panelPixelCount = CGFloat(max(1, activeXRange.count * gridH))

        func isSalientChromatic(_ s: Sample) -> Bool {
            guard s.alpha > 128 else { return false }
            // Exclude dark hair / deep shadows (low V / low luma) even if HSV saturation is noisy
            if s.v < 0.28 || (s.luma < 0.13 && s.v < 0.50) { return false }
            if s.v < 0.38 && (s.s < 0.38 || s.s * s.v < 0.16) { return false }
            // Exclude white / light-gray backgrounds while preserving pastel pink / rose clothes
            if s.s < 0.13 || (s.v > 0.94 && s.s < 0.16) { return false }
            return s.s * s.v >= 0.105
        }

        struct CandidateCluster {
            let score: CGFloat
            let area: CGFloat
            let hue: CGFloat
            let saturation: CGFloat
            let brightness: CGFloat
        }

        var visited = Set<Int>()
        var clusters: [CandidateCluster] = []

        for y in 0..<gridH {
            for x in activeXRange {
                let origin = y * gridW + x
                let seed = samples[origin]
                guard !visited.contains(origin), isSalientChromatic(seed) else { continue }

                var pending = [origin]
                var region: [Int] = []
                visited.insert(origin)

                while let i = pending.popLast() {
                    region.append(i)
                    let cx = i % gridW, cy = i / gridW
                    for (nx, ny) in [(cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)]
                    where activeXRange.contains(nx) && ny >= 0 && ny < gridH {
                        let n = ny * gridW + nx
                        let sample = samples[n]
                        guard !visited.contains(n), isSalientChromatic(sample),
                              hueDistance(sample.h, seed.h) < 0.085 else { continue }
                        visited.insert(n)
                        pending.append(n)
                    }
                }

                // Allow smaller salient features (like red hair or a vivid accessory, >= 5 pixels on 42x42)
                guard region.count >= 5 else { continue }

                var sine: CGFloat = 0, cosine: CGFloat = 0
                var weightedSatSum: CGFloat = 0, weightedValSum: CGFloat = 0, chromaWeightSum: CGFloat = 0
                var centralitySum: CGFloat = 0
                var regionSats: [CGFloat] = []
                regionSats.reserveCapacity(region.count)

                for i in region {
                    let s = samples[i]
                    let chromaW = max(0.05, pow(s.s, 1.45) * pow(s.v, 0.85))
                    sine += sin(s.h * 2 * .pi) * chromaW
                    cosine += cos(s.h * 2 * .pi) * chromaW
                    weightedSatSum += s.s * chromaW
                    weightedValSum += s.v * chromaW
                    chromaWeightSum += chromaW
                    regionSats.append(s.s)
                    let normX = (CGFloat(i % gridW) - panelMinX) / panelSpanX - 0.5
                    let normY = CGFloat(i / gridW) / CGFloat(gridH - 1) - 0.5
                    centralitySum += max(0, 1 - (normX * normX + normY * normY) * 2.1)
                }

                regionSats.sort(by: >)
                let topCount = max(1, regionSats.count / 4)
                let topQuartileSat = regionSats.prefix(topCount).reduce(CGFloat(0), +) / CGFloat(topCount)
                let count = CGFloat(region.count)
                let area = count / panelPixelCount
                let chromaMeanSat = weightedSatSum / max(0.0001, chromaWeightSum)
                // Preserve the vivid core of the region rather than letting soft edges/folds dilute it
                let coreSat = min(1.0, chromaMeanSat * 0.42 + topQuartileSat * 0.58)
                let meanVal = weightedValSum / max(0.0001, chromaWeightSum)
                let centrality = centralitySum / count
                let hue = wrapHue(atan2(sine, cosine) / (2 * .pi))

                // Perceptual salience:
                // 1. De-weight muted skin-tone / beige regions (hue 0.03...0.11 with moderate-low saturation)
                //    so vivid clothing, hair, or colorful accents win over skin/background.
                // 2. Strongly reward high-chroma core saturation while keeping a dedicated boost for
                //    bright pink/rose/magenta/cyan subject colors.
                let clarityBoost: CGFloat = meanVal >= 0.42 ? pow(meanVal, 0.65) : pow(meanVal / 0.42, 2.3) * 0.52
                let highSatBonus: CGFloat = 1.0 + max(0, coreSat - 0.42) * 1.15
                let vividness = pow(coreSat, 1.32) * highSatBonus * clarityBoost
                let isMutedSkinOrBeige = (hue >= 0.028 && hue <= 0.115) && coreSat < 0.48 && meanVal > 0.42
                let isVividPinkOrRed = (hue >= 0.80 || hue <= 0.026) && meanVal >= 0.46 && coreSat >= 0.18
                let hueSalienceFactor: CGFloat = isMutedSkinOrBeige ? 0.54 : (isVividPinkOrRed ? 1.34 : 1.0)
                let largeBlockBoost: CGFloat = (area >= 0.12 && coreSat >= 0.48) ? 1.38 : 1.0
                let spatialWeight = pow(area, 0.40) * (0.56 + 0.54 * centrality) * largeBlockBoost
                let score = spatialWeight * vividness * hueSalienceFactor

                clusters.append(CandidateCluster(
                    score: score,
                    area: area,
                    hue: hue,
                    saturation: coreSat,
                    brightness: meanVal
                ))
            }
        }

        // Merge fragmented regions of similar hue (e.g., hair strands or clothing separated by folds),
        // retaining the more vivid saturation of the dominant fragment.
        if !clusters.isEmpty {
            var merged: [CandidateCluster] = []
            for cluster in clusters.sorted(by: { $0.score > $1.score }) {
                if let idx = merged.firstIndex(where: { hueDistance($0.hue, cluster.hue) < 0.065 }) {
                    let existing = merged[idx]
                    let totalArea = existing.area + cluster.area
                    let w1 = existing.score
                    let w2 = cluster.score
                    let wSum = max(0.0001, w1 + w2)
                    let s1 = sin(existing.hue * 2 * .pi) * w1 + sin(cluster.hue * 2 * .pi) * w2
                    let c1 = cos(existing.hue * 2 * .pi) * w1 + cos(cluster.hue * 2 * .pi) * w2
                    let combinedHue = wrapHue(atan2(s1, c1) / (2 * .pi))
                    let bestSat = max(existing.saturation, cluster.saturation)
                    let blendedSat = (existing.saturation * w1 + cluster.saturation * w2) / wSum
                    merged[idx] = CandidateCluster(
                        score: existing.score + cluster.score * 0.78,
                        area: totalArea,
                        hue: combinedHue,
                        saturation: bestSat * 0.65 + blendedSat * 0.35,
                        brightness: (existing.brightness * w1 + cluster.brightness * w2) / wSum
                    )
                } else {
                    merged.append(cluster)
                }
            }
            clusters = merged.sorted(by: { $0.score > $1.score })
        }

        func boostVibrancy(_ rawSat: CGFloat) -> CGFloat {
            // Lift moderate & vivid colors with a nonlinear curve so they remain vibrant
            // even after blending over the translucent glass material.
            min(0.88, max(0.36, pow(rawSat, 0.66) * 1.08))
        }

        if let primary = clusters.first {
            // Every stop uses an observed region hue. A narrow analogous range
            // prevents small unrelated colors from dominating the bottom of the card.
            let related = clusters.dropFirst().filter {
                hueDistance($0.hue, primary.hue) <= 0.10 && $0.score >= primary.score * 0.20
            }
            var stops = [ThemeStop(hue: primary.hue, saturation: boostVibrancy(primary.saturation), brightness: primary.brightness)]
            for cluster in related.prefix(2) {
                stops.append(ThemeStop(hue: cluster.hue, saturation: boostVibrancy(cluster.saturation), brightness: cluster.brightness))
            }
            // Reuse a sampled hue when the artwork has fewer than three suitable
            // colors; colors(dark:) varies tone without inventing a new hue.
            while stops.count < 3 { stops.append(stops[0]) }
            return Self(stops: stops)
        }

        // Muted / flat artwork fallback: pick the most frequent color cluster
        var bins: [Int: [Sample]] = [:]
        for y in 0..<gridH {
            for x in activeXRange {
                let sample = samples[y * gridW + x]
                guard sample.alpha > 128 else { continue }
                let hueBin = sample.s < 0.10 ? 12 : min(11, Int(sample.h * 12))
                let key = hueBin * 16 + min(3, Int(sample.s * 4)) * 4 + min(3, Int(sample.v * 4))
                bins[key, default: []].append(sample)
            }
        }
        guard let key = bins.keys.sorted().max(by: { bins[$0]!.count < bins[$1]!.count }),
              let common = bins[key], !common.isEmpty else { return nil }
        let sat = common.reduce(CGFloat(0)) { $0 + $1.s } / CGFloat(common.count)
        let val = common.reduce(CGFloat(0)) { $0 + $1.v } / CGFloat(common.count)
        let sine = common.reduce(CGFloat(0)) { $0 + sin($1.h * 2 * .pi) * $1.s }
        let cosine = common.reduce(CGFloat(0)) { $0 + cos($1.h * 2 * .pi) * $1.s }
        let hue = key / 16 == 12 ? CGFloat(0) : wrapHue(atan2(sine, cosine) / (2 * .pi))
        let mutedSat = sat < 0.07 ? 0 : min(0.42, pow(sat, 0.78) * 0.85)
        let stop = ThemeStop(hue: hue, saturation: mutedSat, brightness: val)
        return Self(stops: [stop, stop, stop])
    }

    func colors(dark: Bool) -> [Color] {
        dark ? darkColors : lightColors
    }

    func chip(dark: Bool) -> Color {
        dark ? darkChip : lightChip
    }
}

