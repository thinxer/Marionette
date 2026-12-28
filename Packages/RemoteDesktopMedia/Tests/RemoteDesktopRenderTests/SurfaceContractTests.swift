// Copyright © 2026 Turing Software, LLC
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreVideo
import Foundation
import ColorSync
import Metal
import RemoteDesktopCore
import Testing
@testable import RemoteDesktopRender

/// What real back ends publish: opaque surfaces in sRGB (Standard mode) or Display P3 with the
/// sRGB or PQ transfer function (High Performance).
@Suite struct SurfaceContractTests {
    private enum Tagging {
        case none
        case colorSpace(CFString)
        case displayP3Attachments
    }

    private func frame(width: Int = 16, height: Int = 8, alpha: UInt8, tagging: Tagging, colour: RGB = RGB(200, 40, 10)) throws -> DisplayFrame {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &created) == kCVReturnSuccess)
        let buffer = try #require(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                row[x * 4] = colour.blue
                row[x * 4 + 1] = colour.green
                row[x * 4 + 2] = colour.red
                row[x * 4 + 3] = alpha
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        switch tagging {
        case .none:
            break
        case .colorSpace(let name):
            CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, try #require(CGColorSpace(name: name)), .shouldPropagate)
        case .displayP3Attachments:
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        let size = PixelSize(width: width, height: height)
        return DisplayFrame(display: DisplayID(1), surface: .adopting(buffer), pixelSize: size, damage: .full(size), layoutGeneration: 1)
    }

    @Test func aZeroAlphaByteDoesNotMakeTheDesktopTransparent() throws {
        let renderer = DisplayRenderer()
        renderer.setBackgroundColor(red: 0, green: 0, blue: 1)
        renderer.setGeometry(RenderGeometry(viewSize: CGSize(width: 16, height: 8), deviceScale: 1, contentFrame: CGRect(x: 0, y: 0, width: 16, height: 8)))
        renderer.submit(try frame(alpha: 0, tagging: .none))

        let snapshot = try #require(renderer.snapshot())
        #expect(snapshot.alphaInfo == .noneSkipFirst)
        #expect(try Bitmap(snapshot)[8, 4] == RGB(200, 40, 10))

        try #require(renderer.isAvailable, "no Metal device")
        let composed = try Bitmap(try #require(renderer.renderOffscreen(pixelWidth: 16, pixelHeight: 8)))
        #expect(composed[8, 4].isClose(to: RGB(200, 40, 10)))
    }

    @Test func untaggedSurfacesAreTreatedAsSRGB() throws {
        let renderer = DisplayRenderer()
        #expect(renderer.frameColorSpace == nil)
        renderer.submit(try frame(alpha: 255, tagging: .none))
        #expect(renderer.frameColorSpace?.name == CGColorSpace.sRGB)
        #expect(renderer.snapshot()?.colorSpace?.name == CGColorSpace.sRGB)
    }

    @Test func aDisplayP3SurfaceKeepsItsColourSpace() throws {
        let renderer = DisplayRenderer()
        renderer.submit(try frame(alpha: 0, tagging: .colorSpace(CGColorSpace.displayP3)))
        #expect(renderer.frameColorSpace?.name == CGColorSpace.displayP3)
        let snapshot = try #require(renderer.snapshot(maximumPixelDimension: 8))
        #expect(snapshot.colorSpace?.name == CGColorSpace.displayP3)
        #expect(snapshot.width == 8)

        renderer.submit(try frame(alpha: 255, tagging: .none))
        #expect(renderer.frameColorSpace?.name == CGColorSpace.sRGB)
    }

    @Test func colourAttachmentsWithoutAColourSpaceObjectAreHonoured() throws {
        let renderer = DisplayRenderer()
        renderer.submit(try frame(alpha: 0, tagging: .displayP3Attachments))
        let space = try #require(renderer.frameColorSpace)
        #expect(space.name != CGColorSpace.sRGB)
        #expect(space.isWideGamutRGB)
    }

    @MainActor
    @Test func theLayerIsRetaggedWithTheFramesColourSpace() async throws {
        let renderer = DisplayRenderer()
        #expect(renderer.layer.colorspace?.name == CGColorSpace.sRGB)
        renderer.submit(try frame(alpha: 0, tagging: .colorSpace(CGColorSpace.displayP3)))
        #expect(renderer.layer.colorspace?.name == CGColorSpace.displayP3)
    }

    // MARK: HDR

    /// PQ code values (of 1023) a Mac uses: its desktop's white sits at 100 nits.
    private static let pqWhite: UInt32 = 520
    private static let pqBlack: UInt32 = 0

    /// A 10-bit RGB surface as the decoder makes of a Mac's HDR picture: Display P3, PQ.
    private func hdrFrame(red: UInt32, green: UInt32, blue: UInt32) throws -> DisplayFrame {
        try hdrFrame(width: 16) { _ in SIMD3(red, green, blue) }
    }

    private func hdrFrame(width: Int, pixel: (Int) -> SIMD3<UInt32>) throws -> DisplayFrame {
        let height = 8
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_ARGB2101010LEPacked, attributes as CFDictionary, &created) == kCVReturnSuccess)
        let buffer = try #require(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width {
                let rgb = pixel(x)
                let word = UInt32(3) << 30 | rgb.x << 20 | rgb.y << 10 | rgb.z
                row[x] = word.littleEndian
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let size = PixelSize(width: width, height: height)
        return DisplayFrame(display: DisplayID(1), surface: .adopting(buffer), pixelSize: size, damage: .full(size), layoutGeneration: 1)
    }

    private func pqRow(_ renderer: DisplayRenderer, width: Int) throws -> [SIMD3<UInt32>] {
        let data = try #require(renderer.renderPixels(pixelWidth: width, pixelHeight: 8, format: .bgr10a2Unorm))
        return data.withUnsafeBytes { bytes in
            (0..<width).map { x in
                let word = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self))
                return SIMD3(word >> 20 & 1023, word >> 10 & 1023, word & 1023)
            }
        }
    }

    @Test func theShaderPassesAllPQCodesThroughToCoreAnimation() throws {
        let renderer = DisplayRenderer()
        let rect = CGRect(x: 0, y: 0, width: 1024, height: 8)
        renderer.setGeometry(RenderGeometry(viewSize: rect.size, deviceScale: 1, contentFrame: rect))
        renderer.submit(try hdrFrame(width: 1024) { SIMD3(repeating: UInt32($0)) })
        let row = try pqRow(renderer, width: 1024)
        #expect(row.indices.allSatisfy { row[$0] == SIMD3(repeating: UInt32($0)) })
    }

    @MainActor
    @Test func anHDRFrameSetsTheLayerUpForHDRAndAnSDRFrameSetsItBack() throws {
        let renderer = DisplayRenderer()
        #expect(renderer.layer.pixelFormat == .bgra8Unorm)
        #expect(!renderer.layer.wantsExtendedDynamicRangeContent)

        renderer.submit(try hdrFrame(red: Self.pqWhite, green: Self.pqWhite, blue: Self.pqWhite))
        #expect(renderer.showsHDR)
        #expect(renderer.layer.pixelFormat == .bgr10a2Unorm)
        #expect(renderer.layer.wantsExtendedDynamicRangeContent)
        #expect(renderer.layer.edrMetadata == nil)
        #expect(!renderer.layer.framebufferOnly, "an iPhone's screenshot would mirror the picture")
        let space = try #require(renderer.layer.colorspace)
        #expect(CGColorSpaceIsPQBased(space))
        if #available(iOS 27, macOS 27, visionOS 27, *) {
            #expect(DisplayRenderer.supportsHDRToneMapping)
            #expect(renderer.layer.toneMapMode == .ifSupported)
            #expect(renderer.layer.preferredDynamicRange == .high)
            #expect(renderer.layer.contentsHeadroom == 10)
            #expect(space.copyICCData() != renderer.frameColorSpace?.copyICCData())
            let data = try #require(space.copyICCData())
            let profile = try #require(ColorSyncProfileCreate(data, nil)?.takeRetainedValue())
            let transform = try #require(profile.headroomAdaptiveGainCurve?.colorVolumeTransform)
            #expect(transform.customHDRReferenceWhite == 100)
            let mapping = try #require(transform.adaptiveToneMapping)
            // The profile stores fractional stops rounded to four decimal places.
            let peakStops = log2(Float(10))
            #expect(abs(mapping.baselineHeadroomStops - peakStops) < 0.0001)
            if case .adaptiveGainCurveMapping(let curves) = mapping.method {
                #expect(curves.alternateCurves.map(\.headroomStops) == [0, 1, 2, 3])
                for curve in curves.alternateCurves {
                    let points = curve.controlPoints
                    let white = try #require(points.x.firstIndex(of: 1))
                    #expect(points.y[...white].allSatisfy { $0 == 0 })
                    #expect(points.x.last == 10)
                    let reduction = abs(try #require(points.y.last))
                    #expect(abs(peakStops - reduction - curve.headroomStops) < 0.0001)
                }
            } else {
                Issue.record("Missing desktop gain curves")
            }
        } else {
            #expect(!DisplayRenderer.supportsHDRToneMapping)
            #expect(renderer.layer.toneMapMode == .never)
        }

        renderer.submit(try frame(alpha: 255, tagging: .colorSpace(CGColorSpace.displayP3)))
        #expect(!renderer.showsHDR)
        #expect(renderer.layer.pixelFormat == .bgra8Unorm)
        #expect(!renderer.layer.wantsExtendedDynamicRangeContent)
        #expect(renderer.layer.preferredDynamicRange == .standard)
        #expect(renderer.layer.contentsHeadroom == 0)
        #expect(renderer.layer.edrMetadata == nil)
        #expect(renderer.layer.toneMapMode == .automatic)
        #expect(renderer.layer.framebufferOnly)
        #expect(renderer.layer.colorspace?.name == CGColorSpace.displayP3)
    }

    /// What the renderer would show on an SDR screen, in the picture's own primaries.
    @Test func anHDRFramesSnapshotIsSDRWithTheMacsWhiteAsWhite() throws {
        let renderer = DisplayRenderer()
        renderer.submit(try hdrFrame(red: Self.pqWhite, green: Self.pqWhite, blue: Self.pqWhite))
        let snapshot = try #require(renderer.snapshot(maximumPixelDimension: 8))
        #expect(snapshot.width == 8)
        #expect(snapshot.colorSpace?.name == CGColorSpace.displayP3)
        #expect(snapshot.alphaInfo == .noneSkipFirst)
        let pixel = try Bitmap(snapshot)[4, 2]
        #expect(pixel.red > 235 && pixel.green > 235 && pixel.blue > 235, "got \(pixel)")
    }

    @Test func anHDRFrameDrawnForAnSDRTargetKeepsItsWhiteAndBlack() throws {
        let renderer = DisplayRenderer()
        try #require(renderer.isAvailable, "no Metal device")
        renderer.setGeometry(RenderGeometry(viewSize: CGSize(width: 16, height: 8), deviceScale: 1, contentFrame: CGRect(x: 0, y: 0, width: 16, height: 8)))
        renderer.submit(try hdrFrame(red: Self.pqWhite, green: Self.pqWhite, blue: Self.pqWhite))
        let white = try Bitmap(try #require(renderer.renderOffscreen(pixelWidth: 16, pixelHeight: 8)))[8, 4]
        #expect(white.red > 250 && white.green > 250 && white.blue > 250, "got \(white)")

        renderer.submit(try hdrFrame(red: Self.pqBlack, green: Self.pqBlack, blue: Self.pqBlack))
        let black = try Bitmap(try #require(renderer.renderOffscreen(pixelWidth: 16, pixelHeight: 8)))[8, 4]
        #expect(black.red < 3 && black.green < 3 && black.blue < 3, "got \(black)")
    }

    @Test func srgbWhiteIsEncodedAtTheMacsReferenceWhite() {
        let white = RenderCore.pqEncoded(srgb: SIMD3(1, 1, 1))
        #expect(abs(white.x * 1023 - Double(Self.pqWhite)) < 1.5)
        #expect(RenderCore.pqEncoded(srgb: SIMD3(0, 0, 0)).x < 0.001)
    }
}
