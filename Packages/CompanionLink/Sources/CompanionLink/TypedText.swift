import Foundation

/// What a person typed, as it is carried out.
public enum TypedText {
    /// The text with whatever could disguise it or redraw a line removed: bidirectional
    /// overrides and control characters go, and every run of spaces, tabs, and line breaks
    /// becomes one space. Everything else stays as typed.
    ///
    /// Both ends clean with this one function, so the phone can show the person exactly the
    /// words the Mac will hand a run before they are sent.
    public static func cleaned(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let isDirectional = (0x202A...0x202E).contains(scalar.value)
                || (0x2066...0x2069).contains(scalar.value)
            if isDirectional { continue }
            if scalar.properties.generalCategory == .control {
                // A line break or a tab separates words; any other control character goes.
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    scalars.append(" ")
                }
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
