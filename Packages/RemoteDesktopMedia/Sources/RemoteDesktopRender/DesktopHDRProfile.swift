// Copyright © 2026 Turing Software, LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import CoreGraphics
import ColorSync

/// A Display P3 PQ colour space that tells Core Animation how to map a Mac's desktop.
/// Screen Sharing uses the HDR Video (P3-ST 2084) preset for reference viewing.
/// Match its 1,000-nit limit with alternates for 1×, 2×, 4× and 8× display headroom.
enum DesktopHDRProfile {
    static let sourcePeak = Float(1_000 / RenderCore.referenceWhiteNits)
    static let colorSpace: CGColorSpace? = {
        guard #available(iOS 27, macOS 27, visionOS 27, *) else { return nil }
        return try? makeColorSpace()
    }()
}

@available(iOS 27, macOS 27, visionOS 27, *)
extension DesktopHDRProfile {
    private typealias Tag = ColorSyncProfile.HeadroomAdaptiveGainCurve
    private typealias Mapping = Tag.ColorVolumeTransform.ToneMapping
    private typealias Alternate = Mapping.Method.AlternateCurve

    private static func makeColorSpace() throws -> CGColorSpace? {
        guard let pq = CGColorSpace(name: CGColorSpace.displayP3_PQ),
              let icc = pq.copyICCData(),
              let profile = ColorSyncProfileCreate(icc, nil)?.takeRetainedValue()
        else { return nil }

        // Closely spaced points above white keep interpolation from reversing
        // the order of dim highlights. Sample the rest evenly in stops.
        let grid = (1...27).map { exp2(Float($0) * log2(sourcePeak) / 27) }
        let x: [Float] = [0, 0.5, 1, 1.006, 1.025] + grid
        let alternates = try (0...3).map { index in
            let stops = Float(index)
            let limit = exp2(stops)
            let gains = x.map { gain(at: $0, limit: limit) }
            let points = try Alternate.ControlPoints(x: x, y: gains, slopes: .interpolate)
            return try Alternate(headroomStops: stops, componentMix: .maxRGB, controlPoints: points)
        }
        let curves = try Mapping.Method.AdaptiveGainCurve(chromaticities: .displayP3, alternateCurves: alternates)
        let mapping = try Mapping(baselineHeadroomStops: log2(sourcePeak), method: .adaptiveGainCurveMapping(curves))
        let transform = try Tag.ColorVolumeTransform(
            customHDRReferenceWhite: Float(RenderCore.referenceWhiteNits),
            adaptiveToneMapping: mapping
        )
        let tag = try Tag(colorVolumeTransform: transform)
        guard let tagged = profile.adding(headroomAdaptiveGainCurve: tag),
              let data = ColorSyncProfileCopyData(tagged, nil)?.takeRetainedValue()
        else { return nil }
        return CGColorSpace(iccData: data)
    }

    /// Reduction in stops. Leave desktop colours alone and bring the source
    /// peak exactly to the display limit, scaling all three channels together.
    private static func gain(at value: Float, limit: Float) -> Float {
        let knee = max(1, limit / 2)
        guard value > knee else { return 0 }
        if limit == 1 { return log2(value) }
        let span = limit - knee
        let excess = value - knee
        let end = sourcePeak - knee
        let mapped = knee + span * excess / (span + excess * (1 - span / end))
        return max(0, log2(value / mapped))
    }
}
