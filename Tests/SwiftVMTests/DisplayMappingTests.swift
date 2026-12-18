import AppKit
import Testing
@testable import SwiftVM

@Test func viewPointsMapToGuestPixelsThroughScalingAndLetterboxing() throws {
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
    let point = CGPoint(x: 125, y: 400)
    let standard = try #require(DisplayMapping(pixels: bounds, bounds: bounds))
    #expect(standard.pixel(at: point) == CGPoint(x: 125, y: 100))
    let retina = try #require(DisplayMapping(pixels: CGRect(x: 0, y: 0, width: 1600, height: 1000), bounds: bounds))
    #expect(retina.pixel(at: point) == CGPoint(x: 250, y: 200))
    let wide = try #require(DisplayMapping(pixels: CGRect(x: 0, y: 0, width: 1600, height: 800), bounds: bounds))
    #expect(wide.pixel(at: point) == CGPoint(x: 250, y: 100))
    #expect(wide.pixel(at: CGPoint(x: 800, y: 0)) == CGPoint(x: 1599, y: 799))
    let crop = try #require(DisplayMapping(pixels: CGRect(x: 300, y: 30, width: 1200, height: 1000), bounds: bounds))
    #expect(crop.pixel(at: point) == CGPoint(x: 350, y: 230))
}
