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

    private var timing = Timing.before
    private var reveals = Set<Timing>()
    private var startedAtEdge = false
    private var motion = Motion.unknown

    var label: String {
        "Filter motion \(motion.rawValue) reveal \(revealTiming)"
    }

    private var revealTiming: String {
        guard !reveals.isEmpty else { return "unobserved" }
        guard timing != .before else { return "unplaced" }
        return Timing.allCases.filter { reveals.contains($0) }.map(\.rawValue).joined(separator: "-")
    }

    func revealed() {
        reveals.insert(timing)
    }

    func phaseChanged(touching: Bool, atEdge: Bool?) {
        if touching && timing == .before {
            timing = .during
            startedAtEdge = atEdge == true
        } else if !touching && timing == .during {
            timing = .after
        }
        sample(atEdge: atEdge)
    }

    func sample(atEdge: Bool?) {
        guard startedAtEdge else { return }
        guard let atEdge else {
            startedAtEdge = false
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
                } action: { _, atEdge in
                    observation.sample(atEdge: atEdge)
                }
                .onScrollPhaseChange { _, phase, context in
                    observation.phaseChanged(
                        touching: phase == .tracking || phase == .interacting,
                        atEdge: Self.atEdge(context.geometry)
                    )
                }
                .accessibilityLabel(Text(verbatim: observation.label))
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
