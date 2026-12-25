import Foundation
import Testing
@testable import EasyDisplay

@MainActor struct BoostTests {
    @Test func theSliderSpansTheBoostRange() {
        #expect(BuiltInDisplay.boostNits(forSlider: 1) == BuiltInDisplay.maxBoostNits)
        #expect(BuiltInDisplay.boostNits(forSlider: 0) == BuiltInDisplay.minBoostNits)
        // 600 nits, the panel's normal SDR maximum, sits about three quarters along.
        #expect(abs(BuiltInDisplay.slider(forBoostNits: 600) - 0.775) < 0.001)
    }

    @Test func sliderAndNitsRoundTrip() {
        for nits in stride(from: 10.0, through: 1000, by: 90) {
            #expect(abs(BuiltInDisplay.boostNits(forSlider: BuiltInDisplay.slider(forBoostNits: nits)) - nits) < 0.001)
        }
    }

    @Test func theThermalCeilingFallsWellBeforeThePanelIsHot() {
        #expect(BuiltInDisplay.thermalCeiling(forCelsius: 38) == BuiltInDisplay.maxBoostNits)
        #expect(BuiltInDisplay.thermalCeiling(forCelsius: 45) == BuiltInDisplay.maxBoostNits)
        #expect(BuiltInDisplay.thermalCeiling(forCelsius: 47.5) == 800)
        #expect(BuiltInDisplay.thermalCeiling(forCelsius: 50) == 600)
        #expect(BuiltInDisplay.thermalCeiling(forCelsius: 55) == 600)
        #expect(BuiltInDisplay.thermalCeiling(forCelsius: 70) == 600)
        let ceilings = stride(from: 30.0, through: 60, by: 0.5).map(BuiltInDisplay.thermalCeiling(forCelsius:))
        // Only what boost adds above the panel's own maximum is ever held back.
        #expect(ceilings.allSatisfy { $0 >= 600 })
        #expect(zip(ceilings, ceilings.dropFirst()).allSatisfy { $0 >= $1 })
    }
}

struct AmbientLightTests {
    @Test func theCurveRisesWithTheLightAndReachesTheCeilingInDaylight() {
        let levels = [0.01, 0.5, 5, 30, 150, 400, 800, 2000, 5000, 8000, 20000].map(AmbientLight.nits(forLux:))
        #expect(zip(levels, levels.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(AmbientLight.nits(forLux: 20000) == 1000)
        #expect(AmbientLight.nits(forLux: 0) == AmbientLight.curve[0].nits)
    }

    @Test func theCurvePassesThroughItsPoints() {
        for point in AmbientLight.curve {
            #expect(abs(AmbientLight.nits(forLux: point.lux) - point.nits) < 0.001)
        }
    }
}
