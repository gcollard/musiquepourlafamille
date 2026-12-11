import SwiftUI

struct LoginView: View {
    private enum Field { case address, username, password }

    @Environment(AppSession.self) private var session
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var errorMessage: String?
    @State private var isConnecting = false
    @FocusState private var focus: Field?

    private var canSubmit: Bool {
        !address.isEmpty && !username.isEmpty && !password.isEmpty && !isConnecting
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "music.note.house.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 48)
                    .accessibilityHidden(true)
                Text("Musique pour la famille")
                    .font(.title2.bold())
                    .padding(.bottom, 16)

                TextField("Adresse du serveur", text: $address)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .focused($focus, equals: .address)
                    .submitLabel(.next)
                    .onSubmit { focus = .username }
                    .modifier(LoginFieldStyle())
                TextField("Nom d’utilisateur", text: $username)
                    .textContentType(.username)
                    .focused($focus, equals: .username)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
                    .modifier(LoginFieldStyle())
                SecureField("Mot de passe", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(connect)
                    .modifier(LoginFieldStyle())

                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button(action: connect) {
                    Group {
                        if isConnecting {
                            ProgressView()
                        } else {
                            Text("Se connecter").bold()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
            .padding(24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func connect() {
        guard canSubmit else { return }
        isConnecting = true
        errorMessage = nil
        Task {
            defer { isConnecting = false }
            do {
                try await session.logIn(address: address, username: username, password: password)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct LoginFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
    }
}
