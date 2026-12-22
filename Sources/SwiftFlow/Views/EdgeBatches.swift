import SwiftUI

/// Keep crossing order stable across redraws. Group by stroke within
/// each layer, drawing highlights last.
struct EdgeBatches {
    enum Layer: CaseIterable { case normal, animated, selected, dropTarget }

    struct Key: Hashable {
        let layer: Layer
        let stroke: EdgeStroke?
    }

    private(set) var order: [Key] = []
    private(set) var paths: [Key: Path] = [:]

    mutating func add(_ path: Path, stroke: EdgeStroke?, layer: Layer) {
        let key = Key(layer: layer, stroke: stroke)
        if paths[key] == nil { order.append(key) }
        paths[key, default: Path()].addPath(path)
    }

    func draw(in context: inout GraphicsContext, style: EdgeStyle, phase: CGFloat) {
        for layer in Layer.allCases {
            for key in order where key.layer == layer {
                guard let path = paths[key] else { continue }
                let width = key.stroke?.lineWidth ?? style.lineWidth
                let color = key.stroke?.color ?? style.strokeColor
                switch layer {
                case .normal:
                    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, dash: style.dashPattern))
                case .animated:
                    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, dash: style.animatedDashPattern, dashPhase: -phase))
                case .selected, .dropTarget:
                    let highlight = layer == .selected ? style.selectedStrokeColor : Color.accentColor
                    let base = layer == .selected ? style.selectedLineWidth : style.selectedLineWidth + 1
                    if let stroke = key.stroke {
                        context.stroke(path, with: .color(highlight), lineWidth: max(base, width + 5))
                        context.stroke(path, with: .style(.background), lineWidth: width + 2)
                        context.stroke(path, with: .color(stroke.color), lineWidth: width)
                    } else {
                        context.stroke(path, with: .color(highlight), lineWidth: base)
                    }
                }
            }
        }
    }
}
