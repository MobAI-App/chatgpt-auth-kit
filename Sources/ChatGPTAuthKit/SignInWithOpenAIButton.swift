import SwiftUI

/// "Sign in with OpenAI" SwiftUI button styled to match Apple's `SignInWithAppleButton`
/// conventions: black background, white logo + label, fixed corner radius.
///
/// Logo source: simple-icons (MIT-licensed `openai.svg`), bundled inside the
/// package as a vector image asset.
public struct SignInWithOpenAIButton: View {
    public enum Style {
        case black
        case white       // white background, black foreground (use on dark surfaces)
        case whiteOutline
    }

    public enum Label: String {
        case signIn       = "Sign in with OpenAI"
        case continueWith = "Continue with OpenAI"
        case signInChatGPT = "Sign in with ChatGPT"
    }

    private let label: Label
    private let style: Style
    private let action: () -> Void

    public init(
        label: Label = .signIn,
        style: Style = .black,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.style = style
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image("OpenAILogo", bundle: .module)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 18, height: 18)
                Text(label.rawValue)
                    .font(.system(size: 17, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 16)
            .foregroundColor(foreground)
            .background(background, in: .rect(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
        }
        .buttonStyle(.plain)
    }

    private var foreground: Color {
        switch style {
        case .black: return .white
        case .white, .whiteOutline: return .black
        }
    }
    private var background: Color {
        switch style {
        case .black: return .black
        case .white, .whiteOutline: return .white
        }
    }
    private var borderColor: Color {
        switch style {
        case .whiteOutline: return .black
        default: return .clear
        }
    }
    private var borderWidth: CGFloat { style == .whiteOutline ? 1 : 0 }
}

#Preview {
    VStack(spacing: 16) {
        SignInWithOpenAIButton(action: {})
        SignInWithOpenAIButton(label: .continueWith, action: {})
        SignInWithOpenAIButton(label: .signInChatGPT, style: .white, action: {})
        SignInWithOpenAIButton(style: .whiteOutline, action: {})
    }
    .padding()
}
