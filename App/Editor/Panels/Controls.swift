import EditModel
import SwiftUI

/// A slider that starts at its neutral value. Tap the number to reset it.
struct ValueSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var neutral: Double = 0
    var format = "%.0f"
    var onCommit: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 104, alignment: .leading).lineLimit(1).minimumScaleFactor(0.8)
            Slider(value: $value, in: range) { editing in if !editing { onCommit() } }
                .accessibilityLabel(title)
            Button(String(format: format, value)) {
                value = neutral
                onCommit()
            }
            .buttonStyle(.plain)
            .monospacedDigit()
            .foregroundStyle(value == neutral ? .secondary : .primary)
            .frame(width: 50, alignment: .trailing)
            .accessibilityLabel("Reset \(title)")
        }
        .font(.subheadline)
        .frame(minHeight: 36)
    }
}

/// Sliders for a list of parameters, in the whole edit or in a mask.
struct ParameterSliders: View {
    let parameters: [Parameter]
    @Binding var values: ParameterValues
    let onCommit: () -> Void

    var body: some View {
        ForEach(parameters) { parameter in
            ValueSlider(title: parameter.title,
                        value: Binding(get: { values[parameter] }, set: { values[parameter] = $0 }),
                        range: parameter.range,
                        format: parameter == .exposure ? "%+.2f" : parameter.range.lowerBound < 0 ? "%+.0f" : "%.0f",
                        onCommit: onCommit)
        }
    }
}

/// A row of choices that scrolls sideways.
struct ChipRow<Choice: Hashable>: View {
    let choices: [Choice]
    @Binding var selection: Choice
    let title: (Choice) -> String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(choices, id: \.self) { choice in
                    Button(title(choice)) { selection = choice }
                        .buttonStyle(ChipStyle(isSelected: choice == selection))
                }
            }
            .padding(.horizontal)
        }
        .frame(height: 44)
    }
}

struct ChipStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? .black : .white)
            .background(isSelected ? .white : Color(white: 0.17), in: .capsule)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(.rect)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
