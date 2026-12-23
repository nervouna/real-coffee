#if DEBUG
import Testing
@testable import RealCoffeeiOS

@Suite
@MainActor
struct iOSFilterMotionTests {
    @Test
    func stationaryNeedsBothGestureSamples() {
        let observation = iOSFilterMotion()
        observation.sample(atEdge: true)
        observation.phaseChanged(touching: false, atEdge: true)
        #expect(observation.label == "Filter motion unknown reveal unobserved")
        observation.phaseChanged(touching: true, atEdge: true)
        observation.sample(atEdge: true)
        #expect(observation.label == "Filter motion unknown reveal unobserved")
        observation.phaseChanged(touching: false, atEdge: true)
        #expect(observation.label == "Filter motion stationary reveal unobserved")
    }

    @Test
    func missingGeometryCannotEstablishRestOrReturn() {
        let samples: [(Bool?, Bool?)] = [(nil, true), (false, true), (true, nil)]
        for (baseline, final) in samples {
            let observation = iOSFilterMotion()
            observation.phaseChanged(touching: true, atEdge: baseline)
            observation.sample(atEdge: false)
            observation.phaseChanged(touching: false, atEdge: final)
            #expect(observation.label == "Filter motion unknown reveal unobserved")
        }
    }

    @Test
    func firstTouchAwayFromObservedRestCanDepartAndReturn() {
        let observation = iOSFilterMotion()
        observation.revealed()
        observation.sample(atEdge: true)
        observation.phaseChanged(touching: true, atEdge: false)
        #expect(observation.label == "Filter motion departed reveal before")
        observation.phaseChanged(touching: false, atEdge: true)
        #expect(observation.label == "Filter motion returned reveal before")
    }

    @Test
    func edgeTransitionCanArriveOnEitherSideOfFirstTouch() {
        for geometryFirst in [true, false] {
            let observation = iOSFilterMotion()
            if geometryFirst {
                observation.geometryChanged(from: true, to: false)
                #expect(observation.label == "Filter motion unknown reveal unobserved")
            }
            observation.phaseChanged(touching: true, atEdge: false)
            if !geometryFirst {
                #expect(observation.label == "Filter motion unknown reveal unobserved")
                observation.geometryChanged(from: true, to: false)
            }
            observation.phaseChanged(touching: false, atEdge: false)
            #expect(observation.label == "Filter motion departed reveal unobserved")
            observation.geometryChanged(from: false, to: true)
            #expect(observation.label == "Filter motion returned reveal unobserved")
        }
    }

    @Test
    func preTouchExcursionEndingAtRestIsNotADrag() {
        let observation = iOSFilterMotion()
        observation.geometryChanged(from: true, to: false)
        observation.geometryChanged(from: false, to: true)
        observation.phaseChanged(touching: true, atEdge: true)
        observation.phaseChanged(touching: false, atEdge: true)
        #expect(observation.label == "Filter motion stationary reveal unobserved")
    }

    @Test
    func invalidSamplesBreakContinuityEvenWithPriorRest() {
        let samples: [(Bool?, Bool?, Bool?)] = [(nil, false, true), (true, nil, true), (true, false, nil)]
        for (prior, touch, previous) in samples {
            let observation = iOSFilterMotion()
            observation.sample(atEdge: true)
            observation.sample(atEdge: prior)
            observation.phaseChanged(touching: true, atEdge: touch)
            observation.geometryChanged(from: previous, to: false)
            observation.phaseChanged(touching: false, atEdge: true)
            #expect(observation.label == "Filter motion unknown reveal unobserved")
        }
    }

    @Test
    func aNonTouchPhaseAwayFromRestSupersedesAnEarlierEdge() {
        let observation = iOSFilterMotion()
        observation.sample(atEdge: true)
        observation.phaseChanged(touching: false, atEdge: false)
        observation.phaseChanged(touching: true, atEdge: false)
        observation.phaseChanged(touching: false, atEdge: true)
        #expect(observation.label == "Filter motion unknown reveal unobserved")
    }

    @Test
    func laterTransitionsCannotSupplyMissingInitialEvidence() {
        let observation = iOSFilterMotion()
        observation.phaseChanged(touching: true, atEdge: false)
        observation.geometryChanged(from: nil, to: false)
        observation.geometryChanged(from: false, to: true)
        observation.geometryChanged(from: true, to: false)
        observation.phaseChanged(touching: false, atEdge: false)
        #expect(observation.label == "Filter motion unknown reveal unobserved")
    }

    @Test
    func appearanceAndRevealBeforeTrackingCannotCountAsDragMotion() {
        let observation = iOSFilterMotion()
        observation.revealed()
        observation.sample(atEdge: false)
        observation.sample(atEdge: true)
        #expect(observation.label == "Filter motion unknown reveal unplaced")
        observation.phaseChanged(touching: true, atEdge: true)
        observation.phaseChanged(touching: false, atEdge: true)
        #expect(observation.label == "Filter motion stationary reveal before")
    }

    @Test
    func revealAndReleaseKeepAnObservedDepartureUntilGeometryReturns() {
        let observation = iOSFilterMotion()
        observation.revealed()
        observation.phaseChanged(touching: true, atEdge: true)
        observation.sample(atEdge: false)
        observation.phaseChanged(touching: true, atEdge: false)
        observation.revealed()
        observation.phaseChanged(touching: false, atEdge: false)
        #expect(observation.label == "Filter motion departed reveal before-during")
        observation.revealed()
        #expect(observation.label == "Filter motion departed reveal before-during-after")
        observation.sample(atEdge: true)
        #expect(observation.label == "Filter motion returned reveal before-during-after")
    }

    @Test
    func returnBeforeReleaseAndLaterDepartureRemainDistinct() {
        let observation = iOSFilterMotion()
        observation.phaseChanged(touching: true, atEdge: true)
        observation.sample(atEdge: false)
        observation.phaseChanged(touching: false, atEdge: true)
        #expect(observation.label == "Filter motion returned reveal unobserved")
        observation.sample(atEdge: false)
        #expect(observation.label == "Filter motion redeparted reveal unobserved")
    }
}
#endif
