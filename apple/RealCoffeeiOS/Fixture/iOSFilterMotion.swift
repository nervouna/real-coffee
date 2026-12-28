#if DEBUG
import SwiftUI

@MainActor
@Observable
final class iOSFilterMotion {
    static let fixture: iOSFilterMotion? = {
        guard #available(iOS 18.0, *),
              CommandLine.arguments.contains(iOSUITestFixture.launchArgument),
              CommandLine.arguments.contains("-rcObserveFilterMotion")
        else { return nil }
        return iOSFilterMotion()
    }()

    private enum Motion: String {
        case unknown, stationary, departed, returned, redeparted
    }

    private enum Timing: String, CaseIterable {
        case before, during, after
    }

    private enum Baseline {
        case unseen, edge, awaitingTransition, unavailable
    }

    let pan = iOSFilterPan()
    private var timing = Timing.before
    private var reveals = Set<Timing>()
    private var baseline = Baseline.unseen
    private var motion = Motion.unknown

    var label: String {
        "Filter motion \(motion.rawValue) reveal \(revealTiming)"
    }

    var accessibilityLabel: String {
        let samples = pan.publishedSamples
        return "\(label) pan \(pan.label) native \(samples.label) finger \(samples.fingerLabel)"
    }

    private var revealTiming: String {
        guard !reveals.isEmpty else { return "unobserved" }
        guard timing != .before else { return "unplaced" }
        return Timing.allCases.filter { reveals.contains($0) }.map(\.rawValue).joined(separator: "-")
    }

    func revealed() {
        reveals.insert(timing)
        pan.revealed()
    }

    func phaseChanged(touching: Bool, atEdge: Bool?) {
        if timing == .before {
            if !touching {
                baseline = atEdge == true ? .edge : .unavailable
                return
            }
            timing = .during
            if atEdge == true {
                baseline = .edge
            } else if atEdge == false && baseline == .unseen {
                baseline = .awaitingTransition
                return
            }
        } else if !touching && timing == .during {
            timing = .after
        }
        sample(atEdge: atEdge)
    }

    func geometryChanged(from previous: Bool?, to current: Bool?) {
        if timing == .before || previous == nil {
            sample(atEdge: previous)
        } else if baseline == .awaitingTransition && previous == true && current == false {
            baseline = .edge
        }
        sample(atEdge: current)
    }

    func sample(atEdge: Bool?) {
        if timing == .before {
            if atEdge == true {
                baseline = .edge
            } else if atEdge == nil || baseline == .unseen {
                baseline = .unavailable
            }
            return
        }
        guard baseline == .edge, let atEdge else {
            baseline = .unavailable
            motion = .unknown
            return
        }
        if !atEdge {
            if motion == .returned || motion == .redeparted {
                motion = .redeparted
            } else {
                motion = .departed
            }
        } else if motion == .departed || motion == .redeparted {
            motion = .returned
        } else if timing == .after && motion == .unknown {
            motion = .stationary
        }
    }
}

struct iOSFilterMotionObservation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), let observation = iOSFilterMotion.fixture {
            content
                .onScrollGeometryChange(for: Bool?.self) { geometry in
                    Self.atEdge(geometry)
                } action: { previous, current in
                    observation.geometryChanged(from: previous, to: current)
                }
                .onScrollPhaseChange { _, phase, context in
                    observation.phaseChanged(
                        touching: phase == .tracking || phase == .interacting,
                        atEdge: Self.atEdge(context.geometry)
                    )
                }
                .accessibilityLabel(Text(verbatim: observation.accessibilityLabel))
        } else {
            content
        }
    }

    @available(iOS 18.0, *)
    nonisolated private static func atEdge(_ geometry: ScrollGeometry) -> Bool? {
        let offset = geometry.contentOffset.x + geometry.contentInsets.leading
        guard geometry.containerSize.width > 0, geometry.contentSize.width > 0, offset.isFinite else {
            return nil
        }
        return offset <= 0
    }
}
#endif
