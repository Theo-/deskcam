import SwiftUI

/// Sign-in and verification screens, sharing one animated night-sky shell.
struct AuthScreen: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    static let size = CGSize(width: 380, height: 620)

    private var isMFA: Bool {
        if case .mfa = model.phase { return true }
        return false
    }

    var body: some View {
        ZStack {
            NightSky(animated: !reduceMotion)
            VStack(spacing: 0) {
                FloatingIcon(animated: !reduceMotion)
                    .padding(.top, 44)
                    .staged(appeared, order: 0)

                Text("Desktop Cam")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .padding(.top, 14)
                    .staged(appeared, order: 1)
                Text("Your nursery, floating over your work.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.top, 2)
                    .staged(appeared, order: 1)

                ZStack {
                    if case .mfa(_, _, _, let hint) = model.phase {
                        MFAForm(hint: hint)
                            .transition(.asymmetric(
                                insertion: .move(edge: .trailing).combined(with: .opacity),
                                removal: .move(edge: .trailing).combined(with: .opacity)))
                    } else {
                        SignInForm()
                            .transition(.asymmetric(
                                insertion: .move(edge: .leading).combined(with: .opacity),
                                removal: .move(edge: .leading).combined(with: .opacity)))
                    }
                }
                .padding(.top, 24)
                .staged(appeared, order: 2)

                Spacer(minLength: 16)

                HowItWorks(activeStep: isMFA ? 1 : 0, appeared: appeared)
                    .padding(.bottom, 26)
            }
            .padding(.horizontal, 34)
            .foregroundStyle(.white)
        }
        .frame(minWidth: Self.size.width, maxWidth: .infinity, minHeight: Self.size.height, maxHeight: .infinity)
        .ignoresSafeArea()
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.85), value: isMFA)
        .background(WindowConfigurator(mode: .auth(size: Self.size)))
        .onAppear { appeared = true }
    }
}

// MARK: - Forms

private struct SignInForm: View {
    @EnvironmentObject private var model: AppModel
    @State private var email = ""
    @State private var password = ""
    @FocusState private var focus: Field?
    private enum Field { case email, password }

    var body: some View {
        VStack(spacing: 10) {
            AuthField(symbol: "envelope.fill", focused: focus == .email) {
                TextField("Email", text: $email)
                    .textContentType(.username)
                    .focused($focus, equals: .email)
                    .onSubmit { focus = .password }
            }
            AuthField(symbol: "lock.fill", focused: focus == .password) {
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .onSubmit(submit)
            }
            ErrorLine(message: model.errorMessage)
            PrimaryButton(title: "Sign In", busy: model.isBusy,
                          disabled: email.isEmpty || password.isEmpty, action: submit)
        }
        .onAppear { focus = .email }
    }

    private func submit() {
        guard !email.isEmpty, !password.isEmpty, !model.isBusy else { return }
        Task { await model.signIn(email: email, password: password) }
    }
}

private struct MFAForm: View {
    @EnvironmentObject private var model: AppModel
    let hint: String?
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 10) {
            Text("Enter the code Nanit just sent you\(hint.map { " (\($0))" } ?? "").")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            AuthField(symbol: "number", focused: focused) {
                TextField("Verification code", text: $code)
                    .textContentType(.oneTimeCode)
                    .focused($focused)
                    .onSubmit(submit)
            }
            ErrorLine(message: model.errorMessage)
            PrimaryButton(title: "Verify", busy: model.isBusy, disabled: code.isEmpty, action: submit)
            Button("Use a different account") { model.cancelMFA() }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
                .padding(.top, 2)
        }
        .onAppear { focused = true }
    }

    private func submit() {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !model.isBusy else { return }
        Task { await model.submitMFA(code: trimmed) }
    }
}

private struct AuthField<Content: View>: View {
    let symbol: String
    let focused: Bool
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(focused ? Palette.accent : .white.opacity(0.45))
                .frame(width: 16)
            content
                .textFieldStyle(.plain)
                .font(.body)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.white.opacity(focused ? 0.12 : 0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(focused ? Palette.accent.opacity(0.8) : .white.opacity(0.1), lineWidth: 1)
        }
        .animation(.easeOut(duration: 0.15), value: focused)
        .colorScheme(.dark)
    }
}

private struct PrimaryButton: View {
    let title: String
    let busy: Bool
    let disabled: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(busy ? 0 : 1)
                if busy { ProgressView().controlSize(.small).colorScheme(.dark) }
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(
                LinearGradient(colors: [Palette.accent, Palette.accentDeep], startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 10))
            .brightness(hovering && !disabled ? 0.08 : 0)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(PressScaleStyle())
        .keyboardShortcut(.defaultAction)
        .disabled(disabled || busy)
        .opacity(disabled ? 0.5 : 1)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .animation(.easeOut(duration: 0.15), value: disabled)
        .padding(.top, 4)
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct ErrorLine: View {
    let message: String?
    @State private var shake: CGFloat = 0

    var body: some View {
        Group {
            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color(red: 1, green: 0.62, blue: 0.6))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(Shake(amount: shake))
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .onAppear { withAnimation(.linear(duration: 0.4)) { shake += 1 } }
            }
        }
        .animation(.easeOut(duration: 0.2), value: message)
    }
}

private struct Shake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 5 * sin(amount * .pi * 3), y: 0))
    }
}

// MARK: - How it works

private struct HowItWorks: View {
    let activeStep: Int
    let appeared: Bool

    private let steps: [(symbol: String, title: String, detail: String)] = [
        ("person.badge.key.fill", "Sign in with your Nanit account",
         "Your details go straight to Nanit, the same way the phone app signs in."),
        ("checkmark.shield.fill", "Confirm it's you",
         "Nanit sends a one-time code, like when you set up a new phone."),
        ("pip.fill", "Watch while you work",
         "The live view floats above your windows. Only a session key is kept, in your Mac's Keychain. Never your password."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("HOW IT WORKS")
                .font(.system(size: 10, weight: .semibold))
                .kerning(1.2)
                .foregroundStyle(.white.opacity(0.4))
                .staged(appeared, order: 3)
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: step.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(index == activeStep ? Palette.accent : .white.opacity(0.55))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(index == activeStep ? 0.14 : 0.06), in: Circle())
                        .scaleEffect(index == activeStep ? 1.08 : 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title).font(.caption.weight(.semibold))
                        Text(step.detail)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .opacity(index < activeStep ? 0.5 : 1)
                .staged(appeared, order: 4 + index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Decoration

private enum Palette {
    static let accent = Color(red: 0.49, green: 0.56, blue: 1.0)
    static let accentDeep = Color(red: 0.33, green: 0.30, blue: 0.86)
}

private struct FloatingIcon: View {
    let animated: Bool
    @State private var lifted = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Palette.accent.opacity(0.45))
                .frame(width: 96, height: 96)
                .blur(radius: 30)
                .scaleEffect(lifted ? 1.2 : 0.9)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 104, height: 104)
                .shadow(color: .black.opacity(0.4), radius: 12, y: 8)
                .offset(y: lifted ? -4 : 4)
        }
        .onAppear {
            guard animated else { return }
            withAnimation(.easeInOut(duration: 2.8).repeatForever(autoreverses: true)) { lifted = true }
        }
    }
}

/// Deep-blue gradient with slowly twinkling stars.
private struct NightSky: View {
    let animated: Bool

    private struct Star {
        let x, y, size, phase, speed: Double
    }

    private static let stars: [Star] = {
        var generator = SeededGenerator(seed: 7)
        return (0..<46).map { _ in
            Star(x: .random(in: 0...1, using: &generator),
                 y: .random(in: 0...1, using: &generator),
                 size: .random(in: 0.8...2.2, using: &generator),
                 phase: .random(in: 0...(2 * .pi), using: &generator),
                 speed: .random(in: 0.4...1.3, using: &generator))
        }
    }()

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.19, green: 0.14, blue: 0.48),
                         Color(red: 0.09, green: 0.08, blue: 0.29),
                         Color(red: 0.04, green: 0.04, blue: 0.14)],
                startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Palette.accent.opacity(0.35), .clear],
                           center: UnitPoint(x: 0.5, y: 0.14), startRadius: 0, endRadius: 260)
            TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !animated)) { context in
                Canvas { canvas, size in
                    let time = context.date.timeIntervalSinceReferenceDate
                    for star in Self.stars {
                        let twinkle = animated ? 0.5 + 0.5 * sin(time * star.speed + star.phase) : 0.7
                        let rect = CGRect(x: star.x * size.width, y: star.y * size.height * 0.75,
                                          width: star.size, height: star.size)
                        canvas.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.15 + 0.6 * twinkle)))
                    }
                }
            }
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }
}

/// Small deterministic generator so the star field looks the same on every launch.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private extension View {
    /// Fades and slides the view in, later for higher `order`, to stagger the entrance.
    func staged(_ appeared: Bool, order: Int) -> some View {
        self
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 12)
            .animation(.spring(response: 0.55, dampingFraction: 0.85).delay(0.08 * Double(order)), value: appeared)
    }
}
